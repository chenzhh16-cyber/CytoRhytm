import SwiftUI

// Use AppKit tracking so the first click also works after switching windows.
// A drag keeps its original view even when the pointer leaves the plot.
private struct PointerSurface: NSViewRepresentable {
    let workspace: Workspace
    let update: (CGPoint, CGSize, NSEvent) -> Void
    let gateAt: (CGPoint, CGSize) -> String?
    let hover: (CGPoint?, CGSize) -> Bool

    final class Surface: NSView {
        var handlers: PointerSurface?
        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor:.crosshair) }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
            addTrackingArea(NSTrackingArea(rect:.zero,options:[.inVisibleRect,.activeInKeyWindow,
                .mouseMoved,.mouseEnteredAndExited], owner:self, userInfo:nil))
        }
        override func mouseMoved(with event: NSEvent) {
            let overGate = handlers?.hover(convert(event.locationInWindow,from:nil),bounds.size) ?? false
            if overGate && !event.modifierFlags.contains(.option) { NSCursor.openHand.set() }
            else { NSCursor.crosshair.set() }
        }
        override func mouseEntered(with event: NSEvent) { mouseMoved(with:event) }
        override func mouseExited(with event: NSEvent) { _ = handlers?.hover(nil,bounds.size) }
        private func send(_ event: NSEvent) {
            handlers?.update(convert(event.locationInWindow,from:nil), bounds.size, event)
        }
        // The AppKit surface owns the plot's mouse events, including secondary clicks.
        override func menu(for event: NSEvent) -> NSMenu? {
            guard let m = handlers?.workspace, m.busy == nil else {return nil}
            let menu = NSMenu()
            menu.addItem(withTitle:m.tr("Add to Layout","加入排图"),action:#selector(addFigure),keyEquivalent:"").target = self
            if !m.importing {
                menu.addItem(withTitle:m.tr("Open Layout","打开排图"),action:#selector(openLayout),keyEquivalent:"").target = self
            }
            if let gate = handlers?.gateAt(convert(event.locationInWindow,from:nil),bounds.size) {
                menu.addItem(.separator())
                let item = menu.addItem(withTitle:m.tr("Delete \(gate)…","删除「\(gate)」…"),action:#selector(deleteGate(_:)),keyEquivalent:"")
                item.representedObject = gate; item.target = self
            }
            return menu
        }
        @objc private func deleteGate(_ item:NSMenuItem) {
            if let id = item.representedObject as? String { handlers?.workspace.delete(id) }
        }
        @objc private func addFigure() {
            guard let m = handlers?.workspace else {return}
            m.pin(m.project.selected)
        }
        @objc private func openLayout() { handlers?.workspace.navigate(.layout) }
        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            handlers?.workspace.draggingPlot = true
            send(event)
        }
        override func mouseDragged(with event: NSEvent) { send(event) }
        override func mouseUp(with event: NSEvent) {
            handlers?.workspace.draggingPlot = false
            send(event)
        }
    }
    func makeNSView(context: Context) -> Surface {
        let surface = Surface()
        surface.identifier = NSUserInterfaceItemIdentifier("plot.pointer")
        return surface
    }
    func updateNSView(_ view: Surface, context: Context) { view.handlers = self }
}

struct PlotBoard: View {
    @ObservedObject var model: Workspace
    let frame: Frame
    var printing = false
    var pathHidden = false
    @State private var start: CGPoint?
    @State private var current: CGPoint?
    @State private var trace: [CGPoint] = []
    @State private var hover: CGPoint?
    @State private var editing: (gate: Gate, index: Int)?
    @State private var hot: String?
    private var visible: [Gate] { doc.activeGates.compactMap(model.displayedGate) }
    var doc: Project { model.project }
    var a: Domain { frame.axes[0] }
    var b: Domain { frame.axes[1] }

    private func normal(_ point: CGPoint, _ size: CGSize) -> CGPoint {
        CGPoint(x:min(1,max(0,point.x/size.width)), y:min(1,max(0,point.y/size.height)))
    }
    private func shape(_ first: CGPoint, _ last: CGPoint) -> Gate {
        var gate = Gate(id:"Preview",parent:doc.focus,kind:model.tool.kind,x:doc.x,y:doc.y)
        if model.tool == .rangeX {
            gate.bounds = [a.value(min(first.x,last.x)), a.value(max(first.x,last.x))]
        } else if model.tool == .rangeY {
            gate.bounds = [b.value(1-max(first.y,last.y)), b.value(1-min(first.y,last.y))]
        } else if model.tool == .rectangle || model.tool == .ellipse {
            gate.bounds = [a.value(min(first.x,last.x)), a.value(max(first.x,last.x)),
                           b.value(1-max(first.y,last.y)), b.value(1-min(first.y,last.y))]
        } else {
            gate.cuts = [a.value(last.x), b.value(1-last.y)]
        }
        return gate
    }
    private func handles(_ gate: Gate) -> [CGPoint] {
        func p(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x:a.fraction(x), y:1-b.fraction(y)) }
        if let r = gate.bounds {
            if gate.kind == "rangeX" { return r.map { CGPoint(x:a.fraction($0),y:0.5) } }
            if gate.kind == "rangeY" { return r.map { CGPoint(x:0.5,y:1-b.fraction($0)) } }
            return [p(r[0],r[3]),p(r[1],r[3]),p(r[1],r[2]),p(r[0],r[2])]
        }
        if let c = gate.cuts { return [p(c[0],c[1])] }
        return (gate.vertices ?? []).map { p($0[0],$0[1]) }
    }
    private func target(_ pt: CGPoint, _ size: CGSize) -> (gate:Gate,index:Int)? {
        let saved = visible.reversed()
        let labels = labelBoxes(size)
        for g in saved where labels[g.id]?.contains(pt) == true { return (g,-1) }
        for g in saved {
            if let i = handleIndex(g,pt,size) { return (g,i) }
            let outline = GateOutline(g,axes:frame.axes,size:size)
            if outline.area.contains(pt,eoFill:true) ||
                outline.path.strokedPath(StrokeStyle(lineWidth:7)).contains(pt) { return (g,-1) }
        }
        return nil
    }
    private func handleIndex(_ gate: Gate, _ pt: CGPoint, _ size: CGSize) -> Int? {
        handles(gate).firstIndex { p in
            let dx = gate.kind == "rangeY" ? 0 : p.x*size.width-pt.x
            let dy = gate.kind == "rangeX" ? 0 : p.y*size.height-pt.y
            return hypot(dx,dy) < 9
        }
    }
    private func adjusted(_ gate: Gate, index: Int, end: CGPoint) -> Gate {
        var result = gate
        let points = handles(gate)
        if index == -1, let start {
            func shift(_ values: [Double], _ delta: Double) -> Double {
                let lo = min(0,-(values.min() ?? 0)), hi = max(0,1-(values.max() ?? 1))
                return min(hi,max(lo,delta))
            }
            let dx = shift(points.map { Double($0.x) },Double(end.x-start.x))*(a.high-a.low)
            let dy = shift(points.map { Double($0.y) },Double(end.y-start.y))*(b.low-b.high)
            if let r = gate.bounds {
                if gate.kind == "rangeX" { result.bounds = r.map { $0+dx } }
                else if gate.kind == "rangeY" { result.bounds = r.map { $0+dy } }
                else { result.bounds = [r[0]+dx,r[1]+dx,r[2]+dy,r[3]+dy] }
            } else if let v = gate.vertices { result.vertices = v.map { [$0[0]+dx,$0[1]+dy] } }
            else if let c = gate.cuts { result.cuts = [c[0]+dx,c[1]+dy] }
        } else if gate.vertices != nil {
            result.vertices?[index] = [a.value(end.x),b.value(1-end.y)]
        } else if gate.bounds != nil {
            let opposite = points.count == 2 ? points[1-index] : points[(index+2)%4]
            let xs = [a.value(end.x),a.value(opposite.x)].sorted()
            let ys = [b.value(1-end.y),b.value(1-opposite.y)].sorted()
            result.bounds = gate.kind == "rangeX" ? xs : gate.kind == "rangeY" ? ys : xs + ys
        } else { result.cuts = [a.value(end.x),b.value(1-end.y)] }
        return result
    }
    private func pointer(_ location: CGPoint, _ size: CGSize, _ event: NSEvent) {
        guard model.busy == nil, model.gateNaming == nil else { return }
        let type = event.type
        let p = normal(location,size)
        if type == .leftMouseDown {
            model.selectedOutline = nil
            start = p; current = p; editing = nil; trace = []
            if let gate = model.draft {
                let outline = GateOutline(gate,axes:frame.axes,size:size,quadrant:model.region-1)
                if let i = handleIndex(gate,location,size) { editing = (gate,i) }
                else if outline.area.contains(location,eoFill:true) { editing = (gate,-1) }
            } else if model.polygon.isEmpty, !event.modifierFlags.contains(.option),
                      let hit = target(location,size) {
                if event.clickCount == 2 {
                    start = nil; current = nil; model.choose(focus:hit.gate.id); return
                }
                editing = hit
                NSCursor.closedHand.set()
                return
            }
            if editing == nil {
                model.draft = nil
                if model.tool == .lasso { trace = [p] }
            }
            return
        }
        guard let first = start else { return }
        if let last = trace.last, hypot((p.x-last.x)*size.width,(p.y-last.y)*size.height) >= 4 {
            trace.append(p)
        }
        if type == .leftMouseDragged {
            current = p
            return
        }
        defer { start = nil; current = nil; editing = nil; trace = [] }
        if let edit = editing {
            let saved = model.draft == nil
            NSCursor.crosshair.set()
            if p == first || (saved && hypot((p.x-first.x)*size.width,(p.y-first.y)*size.height) < 2) {
                if saved {model.selectedOutline = edit.gate.id}
                return
            }
            var g = adjusted(edit.gate,index:edit.index,end:p)
            if let r = g.bounds, r[0] == r[1] || (r.count == 4 && r[2] == r[3]) {
                return
            }
            if saved {
                guard let original = doc.activeGates.first(where:{ $0.id == g.id }) else { return }
                if original.kind != g.kind { var restored = original; restored.bounds = g.bounds; g = restored }
                model.moveGate(g)
            } else { model.completeGate(g) }
        } else if model.tool == .lasso {
            guard trace.count >= 3 else { return }
            let vertices = trace.map { [a.value($0.x), b.value(1-$0.y)] }
            model.completeGate(Gate(id:"Preview",parent:doc.focus,kind:"lasso",x:doc.x,y:doc.y,vertices:vertices))
        } else if model.tool == .polygon {
            if let origin = model.polygon.first, model.polygon.count >= 3,
               hypot((origin.x-p.x)*size.width,(origin.y-p.y)*size.height) < 11 {
                model.finishPolygon()
            } else if p != model.polygon.last { model.polygon.append(p) }
        } else if model.tool == .quadrant ||
                    (model.tool == .rangeX && abs(first.x-p.x)*size.width > 3) ||
                    (model.tool == .rangeY && abs(first.y-p.y)*size.height > 3) ||
                    (abs(first.x-p.x)*size.width > 3 && abs(first.y-p.y)*size.height > 3) {
            model.completeGate(shape(first,p))
        }
    }
    private func gateCaption(_ gate:Gate) -> String {
        if model.moving(gate) { return gate.id }
        guard let stat = model.sample?.stats.first(where:{$0.id == gate.id}), let pct = stat.pct_parent else {return gate.id}
        return gate.id + "   " + percent(pct)
    }
    private func labelBoxes(_ size: CGSize) -> [String:CGRect] {
        var used: [CGRect] = []
        var boxes: [String:CGRect] = [:]
        for gate in visible {
            let shape = GateOutline(gate,axes:frame.axes,size:size)
            let box = shape.labelRect(gateCaption(gate),size:size,avoiding:used)
            boxes[gate.id] = box
            used.append(box)
        }
        return boxes
    }
    private func draw(_ gate: Gate, _ ctx: inout GraphicsContext, _ size: CGSize, saved: Bool,
                      active: Bool = false, box: CGRect? = nil) {
        let w = size.width, h = size.height
        let shape = GateOutline(gate,axes:frame.axes,size:size,quadrant:saved ? nil : model.region-1)
        let color = saved && !active ? Theme.ink : Theme.green
        if saved || gate.kind != "quadrant" || model.region != 0 {
            ctx.fill(shape.area,with:.color(color.opacity(saved ? 0.012 : 0.055)),style:FillStyle(eoFill:true))
        }
        ctx.stroke(shape.path,with:.color(.white.opacity(0.93)),lineWidth:3.7)
        ctx.stroke(shape.path,with:.color(color),style:StrokeStyle(lineWidth:active ? 1.8 : 1.4,lineJoin:.round))
        if gate.kind == "quadrant", !saved {
            for j in 0...3 {
                let r = j == 1 || j == 2, up = j < 2
                let selected = model.region == 0 || j+1 == model.region
                ctx.draw(Text("Q\(j+1)").font(.system(size:12,weight:.semibold)).foregroundColor(selected ? color : Theme.ink),
                         at:CGPoint(x:r ? w-9 : 9,y:up ? 16 : h-16),anchor:r ? .trailing : .leading)
            }
        }
        if !saved || active {
            for p in handles(gate) {
                let dot = Path(ellipseIn:CGRect(x:w*p.x-4,y:h*p.y-4,width:8,height:8))
                ctx.fill(dot,with:.color(.white))
                ctx.stroke(dot,with:.color(color),lineWidth:1.6)
            }
        }
        if saved {
            let caption = editing?.gate.id == gate.id ? gate.id : gateCaption(gate)
            let label = ctx.resolve(Text(caption).font(.system(size:12,weight:.semibold)).foregroundColor(color))
            let rect = box ?? shape.labelRect(caption,size:size)
            if gate.cuts == nil && CGRect(origin:.zero,size:size).contains(shape.anchor) && !rect.contains(shape.anchor) {
                var leader = Path()
                leader.move(to:shape.anchor)
                leader.addLine(to:CGPoint(x:max(rect.minX,min(rect.maxX,shape.anchor.x+5)),y:shape.anchor.y >= rect.midY ? rect.maxY-1 : rect.minY+1))
                ctx.stroke(leader,with:.color(color.opacity(0.75)),lineWidth:0.9)
            }
            ctx.fill(Path(roundedRect:rect,cornerRadius:4),with:.color(.white.opacity(0.9)))
            ctx.draw(label,in:rect.insetBy(dx:5,dy:1))
        }
    }

    private func interior(xTicks: [Tick], yTicks: [Tick], histogram:HistogramSeries?) -> some View {
        GeometryReader { _ in
            ZStack {
                Color.white
                Canvas { ctx,size in
                    var lines = Path()
                    for t in xTicks {
                        let x = t.position*size.width
                        lines.move(to:CGPoint(x:x,y:0)); lines.addLine(to:CGPoint(x:x,y:size.height))
                    }
                    for t in yTicks {
                        let y = (1-t.position)*size.height
                        lines.move(to:CGPoint(x:0,y:y)); lines.addLine(to:CGPoint(x:size.width,y:y))
                    }
                    ctx.stroke(lines,with:.color(Theme.grid),style:StrokeStyle(lineWidth:0.65,dash:[3,5]))
                }
                if frame.count == 0 {
                    Text(model.tr("No events in this gate","此门内没有事件")).foregroundColor(.secondary)
                } else if frame.visibleCount(histogram:doc.isHistogram) == 0 {
                    Text(model.tr("No events in view. Check the scale or limits.","图内没有事件，请检查标度或范围")).foregroundColor(.secondary)
                } else if let histogram {
                    HistogramPlot(series:histogram,hover:start == nil && hot == nil ? hover : nil)
                } else if let img = model.image {
                    Image(decorative:img, scale:1).resizable().interpolation(.high).scaledToFit()
                }
                Canvas { ctx,size in
                    let boxes = labelBoxes(size)
                    for var gate in visible where !(model.draft == nil && gate.id == editing?.gate.id) {
                        if let edit = editing, let group = edit.gate.quadrantGroup,
                           gate.quadrantGroup == group, let last = current {
                            gate.cuts = adjusted(edit.gate,index:edit.index,end:last).cuts
                            draw(gate,&ctx,size,saved:true)
                            continue
                        }
                        let active = gate.id == hot || gate.id == model.selectedOutline || gate.id == model.pendingMove?.id
                        draw(gate,&ctx,size,saved:true,active:active,box:boxes[gate.id])
                    }
                    if let edit = editing, let last = current {
                        draw(adjusted(edit.gate,index:edit.index,end:last),&ctx,size,saved:model.draft == nil,active:true)
                    } else if !trace.isEmpty {
                        var line = Path()
                        line.addLines(trace.map { CGPoint(x:$0.x*size.width,y:$0.y*size.height) })
                        ctx.stroke(line,with:.color(.white),lineWidth:3.6)
                        ctx.stroke(line,with:.color(Theme.green),lineWidth:1.9)
                    } else if let first = start, let last = current, model.tool != .polygon, model.tool != .lasso {
                        draw(shape(first,last),&ctx,size,saved:false)
                    } else if let draft = model.draft {
                        draw(draft,&ctx,size,saved:false)
                    }
                    if model.tool == .polygon && !model.polygon.isEmpty {
                        var path = Path()
                        for (i,p) in model.polygon.enumerated() {
                            let v = CGPoint(x:p.x*size.width,y:p.y*size.height)
                            if i == 0 { path.move(to:v) } else { path.addLine(to:v) }
                            let r = i == 0 ? 5.0 : 3.5
                            ctx.fill(Path(ellipseIn:CGRect(x:v.x-r,y:v.y-r,width:2*r,height:2*r)),with:.color(Theme.green))
                        }
                        if let hover { path.addLine(to:hover) }
                        ctx.stroke(path,with:.color(Theme.green),lineWidth:1.7)
                    }
                }
            }
            .clipped().contentShape(Rectangle())
            .overlay {
                if !printing {
                PointerSurface(workspace:model,update:pointer, gateAt:{target($0,$1)?.gate.id}, hover:{ p,size in
                    let hit = model.polygon.isEmpty && model.draft == nil ? p.flatMap { target($0,size)?.gate.id } : nil
                    if hit != hot { hot = hit }
                    if let histogram,model.polygon.isEmpty,let p,size.width > 0,!histogram.bins.isEmpty {
                        // The tooltip is anchored to the bin. Vertical mouse
                        // movement within it need not redraw all gate labels.
                        let n = histogram.bins.count
                        let bin = min(n-1,max(0,Int(p.x/size.width*CGFloat(n))))
                        let center = CGPoint(x:(CGFloat(bin)+0.5)*size.width/CGFloat(n),y:0)
                        if hover != center {hover = center}
                    } else if !model.polygon.isEmpty || hover != nil {hover = p}
                    return hit != nil
                })
                }
            }
            .allowsHitTesting(model.busy == nil && (frame.count > 0 || !visible.isEmpty))
            .accessibilityLabel(model.tr("Events, X \(doc.x), Y \(doc.y)","事件图，横轴 \(doc.x)，纵轴 \(doc.y)"))
        }
    }
    private func ticks(_ domain: Domain, side: CGFloat) -> [Tick] {
        // Keep the origin when the display is too small for every label.
        var shown: [Tick] = []
        for t in domain.ticks {
            if shown.allSatisfy({ abs($0.position-t.position)*side >= 45 }) { shown.append(t) }
        }
        return shown
    }
    private func chart(_ rect: CGRect) -> some View {
        let side = rect.width
        let histogram = doc.isHistogram ? HistogramSeries(frame.histogram,mode:doc.histogramMode ?? .count,total:frame.count) : nil
        let xTicks = ticks(a,side:side), yTicks = ticks(histogram?.axis ?? b,side:side)
        return ZStack(alignment:.topLeading) {
            interior(xTicks:xTicks, yTicks:yTicks,histogram:histogram).frame(width:side,height:side)
                .environment(\.colorScheme,.light)
            Canvas { ctx,size in
                var axes = Path()
                axes.move(to:.zero)
                axes.addLine(to:CGPoint(x:0,y:side)); axes.addLine(to:CGPoint(x:side,y:side))
                for t in xTicks {
                    let x = t.position*side
                    axes.move(to:CGPoint(x:x,y:side)); axes.addLine(to:CGPoint(x:x,y:side+5))
                }
                for t in yTicks {
                    let y = (1-t.position)*side
                    axes.move(to:CGPoint(x:0,y:y)); axes.addLine(to:CGPoint(x:-5,y:y))
                }
                var subdivisions = Path()
                for u in a.minorTicks ?? [] {
                    let x = u*side
                    subdivisions.move(to:CGPoint(x:x,y:side))
                    subdivisions.addLine(to:CGPoint(x:x,y:side+3))
                }
                if !doc.isHistogram {
                    for u in b.minorTicks ?? [] {
                        let y = (1-u)*side
                        subdivisions.move(to:CGPoint(x:0,y:y))
                        subdivisions.addLine(to:CGPoint(x:-3,y:y))
                    }
                }
                ctx.translateBy(x:6,y:0)
                ctx.stroke(subdivisions,with:.color(Theme.muted.opacity(0.8)),lineWidth:0.8)
                ctx.stroke(axes,with:.color(Theme.muted.opacity(0.88)),lineWidth:1)
            }.frame(width:side+7,height:side+7).offset(x:-6).allowsHitTesting(false)
            ForEach(xTicks,id:\.position) { t in
                Text(t.label).fixedSize().position(x:t.position*side,y:side+16)
            }
            ForEach(yTicks,id:\.position) { t in
                Text(t.label).fixedSize().frame(width:50,alignment:.trailing)
                    .position(x:-35,y:(1-t.position)*side)
            }
        }
        .lineLimit(1).truncationMode(.middle).font(.system(size:11.5)).monospacedDigit()
        .foregroundStyle(Theme.muted).frame(width:side,height:side,alignment:.topLeading)
        .offset(x:rect.minX,y:rect.minY)
    }
    var body: some View {
        GeometryReader { g in
            let layout = PlotLayout(size:g.size, hasParent:!printing && !pathHidden && !doc.activeGates.isEmpty,
                                    zoom:printing ? 1 : doc.zoom,tools:!printing)
            ZStack(alignment:.topLeading) {
                chart(layout.plot)
                if printing {
                    Text(model.label(doc.x)+"  ·  "+model.scaleName(doc.scales[doc.x] ?? "linear"))
                        .position(x:layout.plot.midX,y:layout.plot.maxY+38)
                    Text(doc.isHistogram ? (doc.histogramMode ?? .count).title(model) : model.label(doc.y)+"  ·  "+model.scaleName(doc.scales[doc.y] ?? "linear"))
                        .fixedSize().rotationEffect(.degrees(-90)).position(x:layout.plot.minX-61,y:layout.plot.midY)
                } else {
                AxisTitle(m:model,channels:frame.channels,isX:true,side:layout.plot.width)
                    .position(x:layout.plot.midX,y:layout.plot.maxY+37)
                AxisTitle(m:model,channels:frame.channels,isX:false,side:layout.plot.height)
                    .position(x:layout.plot.minX-61,y:layout.plot.midY)
                PlotToolbar(m:model).position(x:38,y:layout.plot.midY)
                if !pathHidden && !doc.activeGates.isEmpty {
                    GateNavigator(m:model,width:layout.inset.width)
                        .frame(height:max(1,g.size.height-19))
                        .offset(x:layout.inset.minX,y:9)
                }
                }
            }.frame(width:g.size.width,height:g.size.height,alignment:.topLeading)
        }
    }
}
