import SwiftUI

extension Color {
    init(plotRGB rgb:UInt32) {
        self.init(.sRGB,red:Double(rgb >> 16 & 255)/255,green:Double(rgb >> 8 & 255)/255,blue:Double(rgb & 255)/255)
    }
    var plotRGB:UInt32 {
        guard let c = NSColor(self).usingColorSpace(.sRGB) else { return 0 }
        func byte(_ n:CGFloat)->UInt32 {UInt32((min(1,max(0,n))*255).rounded())}
        return byte(c.redComponent)<<16 | byte(c.greenComponent)<<8 | byte(c.blueComponent)
    }
}

extension Figure {
    func layerSources(_ doc:Project) -> [Project]? {
        guard let source = source(doc) else {return nil}
        guard let overlay else {return [source]}
        var result = [Project]()
        for layer in overlay.layers {
            guard let i = doc.fingerprints.firstIndex(of:layer.sha) else {return nil}
            var d = source
            d.selected = i; d.focus = layer.gate; d.density = false
            guard d.hasPopulation(d.focus) else {return nil}
            result.append(d)
        }
        return result
    }
    // Color, opacity, and histogram units can be changed without re-reading events.
    var renderKey:Figure {
        var item = viewKey
        item.mode = nil
        if var style = item.overlay {
            style.fill = false
            for i in style.layers.indices {
                style.layers[i].color = 0; style.layers[i].opacity = 1
            }
            item.overlay = style
        }
        return item
    }
}

extension Workspace {
    // A single raw range and transform per axis are essential. Re-bin all traces
    // after taking the union of the automatic ranges, preserving manual limits.
    func overlayTile(_ docs:[Project],token:Int,large:Bool,worker:Bridge? = nil) throws -> BoardTile {
        let bridge = worker ?? self.bridge
        var limits = docs[0].fitGate == true ? [:] : docs[0].ranges ?? [:]
        let names = docs[0].isHistogram ? [docs[0].x] : [docs[0].x,docs[0].y]
        if docs.count > 1 && names.contains(where:{limits[$0] == nil}) {
            for d in docs {
                let axes = try bridge.render(d,token).axes
                for (j,key) in names.enumerated() where d.fitGate == true || d.ranges?[key] == nil {
                    let a = axes[j]
                    limits[key] = [min(limits[key]?.first ?? a.minimum,a.minimum),
                                   max(limits[key]?.last ?? a.maximum,a.maximum)]
                }
            }
        }
        var tiles = [BoardTile]()
        for var d in docs {
            if docs.count > 1 { d.fitGate = nil }
            d.ranges = limits.isEmpty ? nil : limits
            tiles.append(try makeTile(d,token,large:large,worker:worker))
        }
        var first = tiles.removeFirst()
        first.additional = tiles
        return first
    }
    func overlayPreview(_ docs:[Project]) async throws -> BoardTile {
        let token = bridge.ticket()
        return try await withCheckedThrowingContinuation { continuation in
            let work = DispatchWorkItem {
                continuation.resume(with:Result{try self.overlayTile(docs,token:token,large:false)})
            }
            bridge.queue.async(execute:work)
        }
    }
}

struct OverlayEditor: View {
    @ObservedObject var m:Workspace
    let frame:Frame, original:Figure
    @Environment(\.dismiss) private var dismiss
    @State private var style:OverlayStyle
    @State private var histogram:Bool
    @State private var mode:HistogramMode
    @State private var x:String
    @State private var y:String
    @State private var preview:BoardTile?
    @State private var rendered:Figure?
    @State private var error:String?
    init(m:Workspace,frame:Frame,original:Figure) {
        self.m = m; self.frame = frame; self.original = original
        _x = State(initialValue:original.x); _y = State(initialValue:original.y)
        _histogram = State(initialValue:original.histogram)
        _mode = State(initialValue:original.mode ?? .modal)
        let layer = PlotLayer(sha:original.sha,gate:original.gate,color:LinkedMap.tubes[0])
        _style = State(initialValue:original.overlay ?? OverlayStyle(layers:[layer]))
    }
    private var updating:Bool { m.project.currentLayout.figures.contains{$0.id == original.id} }
    private var item:Figure {
        var doc = original.source(m.project) ?? m.project
        let first = style.layers[0]
        doc.focus = first.gate; doc.density = false
        doc.x = x; doc.y = y; doc.isHistogram = histogram; doc.histogramMode = mode
        var f = Figure(doc,doc.fingerprints.firstIndex(of:first.sha) ?? doc.selected)
        f.overlay = style; f.id = original.id
        return f
    }
    private func add(_ i:Int,_ gate:String) {
        let sha = frame.samples[i].sha
        guard !style.layers.contains(where:{$0.sha == sha && $0.gate == gate}) else {return}
        var j = 1
        while style.layers.contains(where:{$0.color == LinkedMap.clusterColor(j)}) {j += 1}
        style.layers.append(PlotLayer(sha:sha,gate:gate,color:LinkedMap.clusterColor(j)))
    }
    private func layer(_ index:Int) -> some View {
        let entry = style.layers[index]
        let tube = frame.samples.first{$0.sha == entry.sha}
        // Resolve by identity in callbacks since macOS color panels can outlive a row.
        let color = Binding<Color>(get:{Color(plotRGB:entry.color)},set:{v in
            if let i = style.layers.firstIndex(where:{$0.id == entry.id}) { style.layers[i].color = v.plotRGB }
        })
        let opacity = Binding<Double>(get:{entry.opacity},set:{v in
            if let i = style.layers.firstIndex(where:{$0.id == entry.id}) {style.layers[i].opacity = v}
        })
        return VStack(spacing:5) {
            HStack {
                ColorPicker(m.tr("Layer color","图层颜色"),selection:color,supportsOpacity:false).labelsHidden()
                VStack(alignment:.leading,spacing:3) {
                    Text(tube?.label ?? "—").fontWeight(.medium)
                    Text(m.gateLabel(entry.gate)).supporting()
                }.lineLimit(1).truncationMode(.middle).help((tube?.file ?? "")+" · "+m.gateLabel(entry.gate))
                Spacer(minLength:2)
                Button {style.layers.swapAt(index,index-1)} label:{Image(systemName:"arrow.up")}
                    .disabled(index == 0).help(m.tr("Move up","上移"))
                Button {style.layers.swapAt(index,index+1)} label:{Image(systemName:"arrow.down")}
                    .disabled(index+1 == style.layers.count).help(m.tr("Move down","下移"))
                Button {style.layers.remove(at:index)} label:{Image(systemName:"xmark")}
                    .disabled(style.layers.count == 1).help(m.tr("Remove layer","移除图层"))
            }.buttonStyle(.plain)
            HStack {
                Text(m.tr("Opacity","不透明度")).supporting()
                Slider(value:opacity,in:0.05...1,step:0.05).controlSize(.small)
                Text("\(Int((100*entry.opacity).rounded()))%").monospacedDigit().supporting().frame(width:39)
            }
        }.padding(9).background(Theme.background,in:RoundedRectangle(cornerRadius:9))
    }
    private var addMenu:some View {
        let gate = style.layers[0].gate
        return Menu {
            Button(m.tr("All samples · ","全部样本 · ")+m.gateLabel(gate)) {
                for i in frame.samples.indices where frame.samples[i].stats.contains(where:{$0.id == gate}) {add(i,gate)}
            }.help(m.tr("Includes only tubes with this gate","仅加入存在该门的样本"))
            Divider()
            ForEach(frame.samples.indices,id:\.self) { i in
                let s = frame.samples[i]
                Menu(s.label) {
                    ForEach(s.stats) {g in
                        Button(m.gateLabel(g.id)) {add(i,g.id)}
                            .disabled(style.layers.contains{$0.sha == s.sha && $0.gate == g.id})
                    }
                }
            }
        } label: {Label(m.tr("Add layer","添加图层"),systemImage:"plus")}.fixedSize()
    }
    private func axis(_ horizontal:Bool) -> some View {
        Picker(horizontal ? "X" : "Y",selection:Binding(get:{horizontal ? x : y},set:{v in
            if horizontal {if v == y {y = x}; x = v} else {if v == x {x = y}; y = v}
        })) { ForEach(frame.channels) {Text($0.label).tag($0.name)} }
    }
    private var settings:some View {
        VStack(alignment:.leading,spacing:10) {
            Picker("",selection:$histogram) {
                Text(m.tr("Scatter","散点图")).tag(false)
                Text(m.tr("Histogram","直方图")).tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            axis(true)
            if histogram {
                Picker("Y",selection:$mode) {
                    ForEach(HistogramMode.allCases,id:\.self) {Text($0.title(m)).tag($0)}
                }
                Text(mode.hint(m)).supporting().fixedSize(horizontal:false,vertical:true)
                Toggle(m.tr("Fill curves","填充峰图"),isOn:$style.fill)
            } else {axis(false)}
            Divider()
            HStack {
                Text(m.tr("Layers","图层")+" · \(style.layers.count)").sectionHeading()
                Spacer()
                addMenu
            }
            ScrollView {
                VStack(spacing:7) {
                    ForEach(Array(style.layers.enumerated()),id:\.element.id) {i,_ in layer(i)}
                }
            }
        }.frame(width:290)
    }
    var body:some View {
        let figure = item, key = figure.renderKey
        return VStack(alignment:.leading,spacing:12) {
            Text(m.tr("Overlay and colors","叠图与颜色")).font(.title3.bold())
            HStack(alignment:.top,spacing:19) {
                settings
                Divider()
                VStack {
                    if let error {Text(error).foregroundStyle(.orange)}
                    else if let preview, rendered == key {
                        ScrollView {FigurePanel(m:m,frame:frame,item:figure,preview:preview).frame(width:346).background(.white).environment(\.colorScheme,.light)}
                    } else {ProgressView()}
                }.frame(width:380).frame(maxHeight:.infinity)
            }.frame(height:416)
            Divider()
            HStack {
                Text(m.tr("All layers share the same axes and bin edges.","所有图层共用坐标范围和分箱边界。")).supporting()
                Spacer()
                Button(m.tr("Cancel","取消")) {dismiss()}.keyboardShortcut(.cancelAction)
                Button(updating ? m.tr("Apply","应用") : m.tr("Add to Layout","加入排图")) {
                    dismiss()
                    if updating {m.updateFigure(figure)} else {m.pinFigure(figure); m.navigate(.layout)}
                }.keyboardShortcut(.defaultAction).disabled(rendered != key || error != nil)
            }
        }.padding(20).background(Theme.surface).tint(Theme.green)
        .task(id:key) {
            error = nil
            guard let sources = figure.layerSources(m.project) else {
                error = m.tr("Remove layers with missing gates.","请移除缺门的图层。"); return
            }
            do {
                try await Task.sleep(nanoseconds:110_000_000)
                let result = try await m.overlayPreview(sources)
                try Task.checkCancellation()
                preview = result; rendered = key
            } catch { if !Task.isCancelled {self.error = error.localizedDescription} }
        }
    }
}
