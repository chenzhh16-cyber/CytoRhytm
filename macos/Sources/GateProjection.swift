import SwiftUI

extension Project {
    var availableMaps:[Embedding] {
        (embeddings ?? []).filter{$0.options.indices.contains(selected)}
    }

    // Old gates store the clustering run but no embedding ID. Only infer a
    // projection when a single compatible run exists. Never use the last tab.
    func originalMap(for name:String) -> UUID? {
        guard let gate = activeGates.first(where:{$0.id == name && $0.kind == "membership"}) else {return nil}
        if let id = gate.embeddingID {return availableMaps.contains(where:{$0.id == id}) ? id : nil}
        guard gate.origin != nil else {return nil}
        let candidates = availableMaps.filter{$0.options.parent == gate.parent}
        return candidates.count == 1 ? candidates[0].id : nil
    }
    var gateMapID: UUID? {
        if let choice = gateAxes,choice.gate == focus { return choice.embedding }
        return originalMap(for:focus)
    }
    func projectionFigure(_ id:UUID,gate:String) -> Figure? {
        guard let map = embeddings?.first(where:{$0.id == id}), map.options.indices.contains(selected),
              hasPopulation(gate) else {return nil}
        let lineage = ancestry(gate,selected)
        let clusterID = lineage.lazy.compactMap { item -> UUID? in
            guard let origin = item.origin,let first = origin.split(separator:"/").first else {return nil}
            return UUID(uuidString:String(first))
        }.first
        let cluster = clusterRuns?.first{$0.id == clusterID && $0.residual == residual && $0.tubeModes == tubeModes}
        var source = self
        source.focus = gate
        var figure = Figure(source,selected)
        let filter = MapFilter(x:x,y:y,color:cluster == nil ? "" : MapFilter.byCluster,tube:selected,gate:gate)
        figure.map = MapSource(gateOnly:true,run:id,filter:filter,cluster:cluster?.id,groups:nil,
                               legendSlots:cluster.map{$0.options.k+1} ?? 1)
        return figure
    }
    // A membership gate's detector pair is only a fallback for switching axes.
    // Preserve its UMAP source for the gate and the parent plane it was drawn on.
    func gateFigure(_ name:String, definedBy gate:Gate? = nil) -> Figure {
        if let gate, let id = originalMap(for:gate.id), let figure = projectionFigure(id,gate:name) {
            return figure
        }
        if gate == nil, let id = name == focus ? gateMapID : originalMap(for:name),
           let figure = projectionFigure(id,gate:name) {return figure}
        var source = gate.map{plane(for:name,definedBy:$0)} ?? self
        source.focus = name
        return Figure(source,selected)
    }

    func lineagePlot(_ name:String) -> Figure {
        if name == focus || originalMap(for:name) != nil {return gateFigure(name)}
        if let step = ancestry(focus,selected).first(where:{$0.parent == name}) {
            return gateFigure(name,definedBy:step)
        }
        let gate = activeGates.first{$0.parent == name} ?? activeGates.first{$0.id == name}
        return gateFigure(name,definedBy:gate)
    }

    func gallery(_ i:Int) -> [Figure] {
        guard fingerprints.indices.contains(i) else {return []}
        var doc = self
        doc.selected = i
        var seen = Set<Figure>(), list = [Figure]()
        func append(_ item:Figure) {
            if seen.insert(item.viewKey).inserted {list.append(item)}
        }
        let tree = doc.activeGates
        for (name,_) in doc.orderedTree() {
            for gate in tree where gate.parent == name && doc.hasPopulation(gate.id) {
                append(doc.gateFigure(name,definedBy:gate))
            }
            for page in pages {
                for item in page.figures where item.overlay == nil && item.sha == fingerprints[i] && item.gate == name {
                    if item.map == nil {append(item)}
                    else if let map = item.map,map.gateOnly == true, map.exists(in:doc),
                            let figure = doc.projectionFigure(map.run,gate:name) {append(figure)}
                }
            }
        }
        if list.isEmpty { append(doc.gateFigure(doc.hasPopulation(focus) ? focus : "All")) }
        return list
    }

}

// The fit defines the coordinate system, never the denominator. Restrict
// membership by (tube, raw row) only *after* computing joint axis ranges.
struct GateProjection {
    struct Point {
        let position:SIMD2<Float>
        let row:UInt32
        var group:UInt32 = 0
    }
    let figure:Figure
    let tile:BoardTile
    let points:[Point]
    static func render(_ doc:Project,figure:Figure,run:Embedding,bridge:Bridge,token:Int) throws -> Self {
        guard let map = figure.map,let tube = map.filter.tube,let gate = map.filter.gate,
              run.id == map.run, map.exists(in:doc),run.current(doc) else {throw Failure("Missing UMAP source")}
        var source = doc
        source.selected = tube; source.focus = gate
        let range = run.keys.withUnsafeBytes { raw -> Range<Int> in
            let keys = raw.bindMemory(to:UInt32.self)
            func lower(_ index:Int)->Int {
                var a = 0,b = run.details.count
                while a < b {
                    let mid = (a+b)/2
                    if Int(keys[mid*2]) < index {a = mid+1} else {b = mid}
                }
                return a
            }
            return lower(tube)..<lower(tube+1)
        }
        let plane = try LinkedMap.coordinates(run,extent:.full,range:range)
        let keys = run.keys.subdata(in:range.lowerBound*8..<range.upperBound*8)
        let matches = keys.isEmpty ? Data() : try bridge.linkRows(source,keys,"",token)
        let labels = doc.clusterRuns?.first{$0.id == map.cluster}?.result.assignments
        let groups = LinkedMap.match(keys:keys,labels)
        var ids = Set<Int>(), points = [Point]()
        matches.withUnsafeBytes { raw in
            let flags = raw.bindMemory(to:Float.self)
            keys.withUnsafeBytes { rows in
                let values = rows.bindMemory(to:UInt32.self)
                for i in LinkedMap.drawOrder(range.count) where flags[4*i+3] == 1 {
                    let group = groups.isEmpty ? 0 : groups[i]
                    if !groups.isEmpty {ids.insert(group)}
                    points.append(Point(position:plane.points[i],row:values[i*2+1],group:UInt32(group)))
                }
            }
        }
        let image = try Self.image(points,tube:tube,clustered:!groups.isEmpty)
        var tile = BoardTile(image:image,bins:nil,axes:plane.axes,count:points.count,visible:points.count)
        tile.mapCounts = MapCounts(selected:nil,outside:0,clusters:ids.sorted())
        return GateProjection(figure:figure,tile:tile,points:points)
    }

    static func image(_ points:[Point],tube:Int,clustered:Bool,metal:MapMetal? = .shared) throws -> CGImage {
        if let image = metal?.projection(points,tube:tube,clustered:clustered) {return image}
        var pixels = Array(repeating:UInt32(0xffffff),count:LinkedMap.size*LinkedMap.size)
        for point in points {
            let color = clustered ? LinkedMap.clusterColor(Int(point.group)) : LinkedMap.tubes[tube % LinkedMap.tubes.count]
            LinkedMap.dot(&pixels,point.position,color,false)
        }
        return try LinkedMap.bitmap(pixels)
    }

    // CGRect uses half-open Double bounds, including the Double subtraction
    // on the inverted y axis. Find the first Float satisfying each inequality
    // so rounding the brush cannot add or drop a boundary event.
    static func selection(_ points:[Point],_ rect:CGRect,n:Int,metal:MapMetal? = .shared) -> (Data,Int) {
        if let metal, !rect.isEmpty, !rect.isInfinite, !rect.isNull {
            func first(_ test:(Double)->Bool) -> Float {
                var lo:UInt32 = 0, hi = Float(1).nextUp.bitPattern
                while lo < hi {
                    let mid = (lo+hi)/2
                    if test(Double(Float(bitPattern:mid))) {hi = mid} else {lo = mid+1}
                }
                return Float(bitPattern:lo)
            }
            // Projection points always use the full, padded [0,1] extent.
            let bounds = SIMD4(first{$0 >= rect.minX},first{1-$0 < rect.maxY},
                               first{$0 >= rect.maxX}.nextDown,first{1-$0 < rect.minY}.nextDown)
            if let result = metal.projectionSelection(points,n:n,bounds:bounds) {return result}
        }
        var bits = Data(count:(n+7)/8), count = 0
        for point in points {
            let p = CGPoint(x:Double(point.position.x),y:1-Double(point.position.y))
            let index = Int(point.row)
            if rect.contains(p),index < n {bits[index/8] |= 1 << (index%8);count += 1}
        }
        return (bits,count)
    }
}

extension Workspace {
    func showGateAxes(_ embedding:UUID?) {
        guard busy == nil else {return}
        var d = project
        d.gateAxes = GateAxes(gate:d.focus,embedding:embedding)
        d.schema = max(6,d.schema)
        load(d)
    }

    // A brush on a sampled plot can only contain events with coordinates.
    // A child built from a cluster, by contrast, includes its full membership.
    func brushProjection(_ rect:CGRect) {
        guard let view = gateProjection,let map = view.figure.map,let tube = map.filter.tube,
              let frame,let n = frame.samples[tube].acquired,project.selected == tube,
              project.focus == map.filter.gate,gateNaming == nil,busy == nil else {return}
        let (bits,count) = GateProjection.selection(view.points,rect,n:n)
        guard count > 0 else {note = tr("No events in selection","选区中没有事件");return}
        var child = Gate(id:"Preview",parent:project.focus,kind:"membership",x:project.x,y:project.y,
                         members:[project.fingerprints[tube]:bits],origin:"UMAP",embeddingID:map.run)
        child.freezeAxes(project.scales)
        let naming = GateNaming(child,counts:[count],region:0,frame:frame,project:project,language:language)
        var d = project
        d.appendGates(naming.added)
        d.schema = max(6,d.schema);d.gateAxes = nil
        load(d,edit:true) { self.gateNaming = naming }
    }
}

struct GateMapPicker:View {
    @ObservedObject var m:Workspace
    var dismiss:()->Void = {}
    var body:some View {
        let doc = m.project
        let active = m.gateProjection?.figure.map?.run
        let original = doc.originalMap(for:doc.focus)
        if doc.availableMaps.count == 1,active == nil,let run = doc.availableMaps.first {
            Button {dismiss();m.showGateAxes(run.id)} label:{
                Label("UMAP",systemImage:"point.3.connected.trianglepath.dotted")
            }.fixedSize().buttonStyle(.plain).foregroundStyle(Theme.green)
                .help(m.tr("Show UMAP 1 × UMAP 2","查看 UMAP 1 × UMAP 2"))
        } else {
        Menu {
            ForEach(doc.availableMaps) { run in
                let index = (doc.embeddings?.firstIndex{$0.id == run.id} ?? 0)+1
                let hint = run.id == original ? m.tr(" · Original"," · 原图") : ""
                let label = "UMAP \(index) · "+m.gateLabel(run.options.parent)+" · "+run.details.count.formatted()+hint
                Button {dismiss();m.showGateAxes(run.id)} label:{
                    if active == run.id { Label(label,systemImage:"checkmark") }
                    else {Text(label)}
                }
            }
        } label: {
            HStack(spacing:4) {
                Image(systemName:"point.3.connected.trianglepath.dotted")
                if let index = doc.embeddings?.firstIndex(where:{$0.id == active}) {
                    Text(m.tr("UMAP run \(index+1)","UMAP 第 \(index+1) 次"))
                } else {Text("UMAP")}
                Image(systemName:"chevron.down").font(.caption2)
            }.fixedSize()
        }.quietMenu().foregroundStyle(Theme.green).help(m.tr("Show UMAP 1 × UMAP 2","查看 UMAP 1 × UMAP 2"))
        }
    }
}

struct GateProjectionChart:View {
    @ObservedObject var m:Workspace
    let view:GateProjection
    let frame:Frame
    let pathHidden:Bool
    var body:some View {
        GeometryReader { g in
            let path = !pathHidden && !m.project.activeGates.isEmpty
            let layout = PlotLayout(size:g.size,hasParent:path)
            let r = layout.plot
            ZStack(alignment:.topLeading) {
                if let bitmap = view.tile.image {
                    BrushPlot(image:bitmap,select:m.brushProjection)
                        .frame(width:r.width,height:r.height).offset(x:r.minX,y:r.minY)
                        .contextMenu {
                            Button(m.tr("Add to Layout","加入排图")) {m.pinFigure(view.figure)}
                            Button(m.tr("Original channels","原始通道")) {m.showGateAxes(nil)}
                        }
                }
                if view.points.isEmpty {
                    Text(m.tr("No events in this gate have coordinates in this UMAP.","此门在这次 UMAP 中没有带坐标的事件。"))
                        .supporting().position(x:r.midX,y:r.midY)
                }
                ForEach(view.tile.axes[0].ticks,id:\.position) { tick in
                    Text(tick.label).position(x:r.minX+r.width*tick.position,y:r.maxY+14)
                }
                ForEach(view.tile.axes[1].ticks,id:\.position) { tick in
                    Text(tick.label).fixedSize().frame(width:44,alignment:.trailing)
                        .position(x:r.minX-30,y:r.maxY-r.height*tick.position)
                }
                AxisTitle(m:m,channels:frame.channels,isX:true,side:r.width).position(x:r.midX,y:r.maxY+38)
                AxisTitle(m:m,channels:frame.channels,isX:false,side:r.height).position(x:r.minX-60,y:r.midY)
                if path {
                    GateNavigator(m:m,width:layout.inset.width)
                        .frame(height:max(1,g.size.height-19)).offset(x:layout.inset.minX,y:9)
                }
            }.frame(width:g.size.width,height:g.size.height,alignment:.topLeading)
                .monospacedDigit().font(.system(size:11.5)).foregroundStyle(Theme.muted)
        }
        HStack(spacing:8) {
            Image(systemName:"rectangle.dashed")
            Text(m.tr("Drag to create a child gate from mapped events in this tube.","拖框创建子门，仅包含本管框内有坐标的事件。"))
            Spacer()
            let missing = frame.count-view.points.count
            if missing > 0 {
                Text(m.tr("\(missing.formatted()) without coordinates","\(missing.formatted()) 个事件无坐标")).foregroundStyle(.orange)
            }
        }.padding(.horizontal,20).frame(height:42).supporting()
    }
}

extension LinkedMap {
    var selectedTubes:[Int] {
        counts.keys.filter{includes($0) && (counts[$0] ?? 0)>0}.sorted()
    }
}

extension Workspace {
    func saveMapSelection(_ name:String) {
        guard let map = linked,map.filter.gate == nil,let frame,
              let run = project.embeddings?[map.index],let selected = run.selection,
              run.current(project),!map.selectedTubes.isEmpty else {return}
        let tubes = map.selectedTubes
        var members = [String:Data]()
        // Both keys and tube IDs are sorted. Build one full-length row mask
        // per tube, independent of future changes to the temporary brush.
        run.keys.withUnsafeBytes { raw in
            let keys = raw.bindMemory(to:UInt32.self)
            var j = 0
            for tube in tubes {
                let n = frame.samples[tube].acquired ?? 0
                var bits = Data(count:(n+7)/8)
                while j < selected.count && Int(keys[2*j]) < tube {j += 1}
                while j < selected.count && Int(keys[2*j]) == tube {
                    let row = Int(keys[2*j+1])
                    if selected[j] == 1 && row < n {bits[row/8] |= 1 << (row%8)}
                    j += 1
                }
                members[project.fingerprints[tube]] = bits
            }
        }
        let origin = map.filter.color == MapFilter.byCluster ? project.cluster.map{$0.id.uuidString+"/UMAP"} : nil
        let gate = Gate(id:name,parent:run.options.parent,kind:"membership",x:map.filter.x,y:map.filter.y,
                        members:members,origin:origin ?? "UMAP",embeddingID:run.id)
        addMembership(gate,to:tubes,preferred:map.filter.tube)
    }
}

struct MapGateSheet:View {
    @ObservedObject var m:Workspace
    let frame:Frame,run:Embedding,map:LinkedMap
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    var body:some View {
        let tubes = map.selectedTubes
        let clean = name.trimmingCharacters(in:.whitespacesAndNewlines)
        let valid = m.validPopulationName(clean,indices:tubes)
        VStack(alignment:.leading,spacing:14) {
            Text(m.tr("Create a child gate from selection","将 UMAP 选区创建为子门")).font(.title3.bold())
            HStack {
                Text(m.gateLabel(run.options.parent)).lineLimit(1)
                Image(systemName:"chevron.right").foregroundStyle(Theme.muted)
                TextField(m.tr("Child gate name","子门名称"),text:$name).textFieldStyle(.roundedBorder).frame(minWidth:190)
            }
            if run.details.count < run.details.available {
                Text(m.tr("Sampled UMAP. Only selected events with coordinates are included. Unmapped events remain in the parent.",
                          "本图为抽样 UMAP。子门只包含框内有坐标的事件，未抽样的事件仍保留在父门。"))
                    .foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true)
            }
            Text(m.tr("Tubes with selected events","创建范围 · 有选中事件的样本")).sectionHeading()
            ScrollView {
                VStack(spacing:8) {
                    ForEach(tubes,id:\.self) { i in
                        HStack {
                            Text(frame.samples[i].label).lineLimit(1)
                            Spacer()
                            Text((map.counts[i] ?? 0).formatted()+" / "+(map.totals[i] ?? 0).formatted()).monospacedDigit()
                        }
                    }
                }.padding(10)
            }.frame(height:min(140,CGFloat(tubes.count)*25+20)).background(Theme.background,in:RoundedRectangle(cornerRadius:8))
            if !clean.isEmpty && !valid {
                Text(m.tr("Enter a unique name of up to 48 characters.","请输入不重复的门名，最多 48 个字符。")).foregroundStyle(.orange)
            }
            HStack {
                Button(m.tr("Cancel","取消")) {dismiss()}.keyboardShortcut(.cancelAction)
                Spacer()
                Button(m.tr("Create and view","创建并查看")) {dismiss();m.saveMapSelection(clean)}
                    .keyboardShortcut(.defaultAction).disabled(!valid || tubes.isEmpty)
            }
        }.padding(22).frame(width:455).background(Theme.surface)
    }
}
