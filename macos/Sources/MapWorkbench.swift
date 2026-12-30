import SwiftUI

struct MapWorkbench: View {
    @ObservedObject var m: Workspace
    let frame: Frame
    @State private var samples = Set<Int>()
    @State private var parent = "All"
    @State private var dna = ""
    @State private var confirmed = false
    @State private var center = ""
    private var populations: [String] {
        var seen = Set<String>()
        return frame.samples.flatMap(\.stats).map(\.id).filter { seen.insert($0).inserted }
    }
    private var missing: Int {
        samples.filter { i in !frame.samples[i].stats.contains(where:{$0.id == parent}) }.count
    }
    private var settings: AnalysisOptions {
        AnalysisOptions(kind:.cycle,indices:samples.sorted(),features:[dna],
                        parent:parent,confirmed:confirmed,center:Double(center))
    }
    private var canRun: Bool {
        if samples.isEmpty {return false}
        if missing > 0 { return false }
        return confirmed && !dna.isEmpty && (center.isEmpty || (Double(center) ?? 0) > 0 && Double(center)?.isFinite == true)
    }
    private var eligible: Int {
        samples.reduce(0) { count,i in count + (frame.samples[i].stats.first{$0.id == parent}?.count ?? 0) }
    }
    private func choice<T:Hashable>(_ id: T, _ group: Binding<Set<T>>) -> Binding<Bool> {
        Binding(get:{group.wrappedValue.contains(id)}, set:{ checked in
            if checked { group.wrappedValue.insert(id) } else { group.wrappedValue.remove(id) }
        })
    }
    private var setup: some View {
        VStack(alignment:.leading,spacing:13) {
            HStack {
                Text(m.name(.cycle)).font(.system(size:15,weight:.semibold))
                Spacer()
                Text("CPU").font(.system(size:11,weight:.semibold)).foregroundStyle(Theme.green)
                    .padding(.vertical,3)
            }
            if let index = m.project.cycleIndex {
                Picker(m.tr("Result","结果"), selection:Binding(get:{index},set:m.selectCycle)) {
                    ForEach(m.project.cycleResults.indices,id:\.self) { i in
                        let o = m.project.cycleResults[i].options
                        Text("\(i+1) · \(m.gateLabel(o.parent)) · \(o.features.first ?? "")").tag(i)
                    }
                }
            }
            Picker(m.tr("Population","群体"),selection:$parent) {
                if !populations.contains(parent) {Text(m.gateLabel(parent)).tag(parent)}
                ForEach(populations,id:\.self) { id in Text(m.gateLabel(id)).tag(id) }
            }
            if missing > 0 {
                Text(m.tr("Gate missing in \(missing) tube(s)","有 \(missing) 管无此门")).foregroundStyle(.orange)
            }
            Divider()
            ScrollView {
                VStack(alignment:.leading,spacing:9) {
                    HStack {
                        Text(m.tr("Samples","样本")).sectionHeading()
                        Text("\(samples.count) / \(frame.samples.count)").supporting()
                        Spacer()
                        Button(m.tr("All","全选")) { samples = Set(frame.samples.indices) }
                            .buttonStyle(.plain).foregroundStyle(Theme.green)
                    }
                    GroupSelectionMenu(m:m,eligible:Set(frame.samples.indices),selection:$samples)
                    ForEach(frame.samples.indices,id:\.self) { i in
                        Toggle(isOn:choice(i,$samples)) {
                            Text(frame.samples[i].label).lineLimit(1).truncationMode(.middle)
                        }.help(frame.samples[i].file)
                    }
                    Divider().padding(.vertical,3)
                    Text(m.tr("DNA area","DNA 面积")).sectionHeading()
                    Picker("",selection:$dna) {
                        Text(m.tr("Select channel","选择通道")).tag("")
                        ForEach(frame.channels){ c in Text(c.label).tag(c.name) }
                    }.labelsHidden()
                    .onChange(of:dna) { _,value in
                        if value != m.report?.options.features.first { confirmed = false }
                    }
                    Text(m.tr("G0/G1 peak · linear units","G0/G1 峰 · 线性单位")).supporting()
                    TextField(m.tr("Automatic","自动"),text:$center)
                    Toggle(m.tr("DNA channel and singlets verified","已核对 DNA 通道与单细胞门"),isOn:$confirmed)
                        .fixedSize(horizontal:false,vertical:true)
                }.toggleStyle(.checkbox).tint(Theme.green).padding(.horizontal,2)
            }
            Divider()
            Text(m.tr("\(eligible.formatted()) eligible events","可用 \(eligible.formatted()) 个事件")).supporting()
            Button { m.analyze(settings) } label: {
                Text(m.report == nil ? m.tr("Run analysis","运行分析") : m.tr("Run as new result","计算并另存结果")).frame(maxWidth:.infinity)
            }.buttonStyle(ActionStyle(primary:true)).disabled(!canRun || frame.hasPendingSamples)
        }.padding(16).workbenchRail()
    }
    var body: some View {
        HStack(spacing:0) {
            setup
            ReportView(m:m,settings:settings).canvasPane()
        }.onChange(of:m.project.cycleIndex,initial:true) { _,_ in
            samples = Set(frame.samples.indices); parent = m.project.focus
            if let saved = m.report?.options {
                samples = Set(saved.indices); parent = saved.parent
                dna = saved.features.first ?? ""; center = saved.center.map{ String($0) } ?? ""; confirmed = saved.confirmed
            }
        }.onChange(of:parent) { _,value in
            if value != m.report?.options.parent { confirmed = false }
        }
    }
}

// The renderer assigns nine discrete colors in padded, transformed space.
// The outer ticks mark the observed extrema, slightly inside that padding.
struct MapScaleBar: View {
    let scale: MapColorScale
    private var labels: [String] {
        for precision in 4...9 {
            let text = scale.values.map { value in
                if (0.001..<1e7).contains(abs(value)) {
                    return value.formatted(.number.precision(.significantDigits(1...precision)))
                }
                return String(format:"%.*g",precision,value)
            }
            if Set(text).count == text.count { return text }
        }
        return scale.values.map { String($0) }
    }
    var body: some View {
        let ticks = labels
        Canvas { context, size in
            let colors = LinkedMap.gradient
            let single = ticks.count == 1
            let font = Font.system(size:11.5,design:.monospaced)
            let text = ticks.map { context.resolve(Text($0).font(font).foregroundColor(Theme.ink)) }
            let maxWidth = text.map { $0.measure(in:size).width }.max() ?? 0
            let margin = ceil(maxWidth/2)
            let width = max(1,size.width-2*margin)
            let n = single ? 1 : colors.count
            for i in 0..<n {
                let left = margin+width*CGFloat(i)/CGFloat(n)
                let right = margin+width*CGFloat(i+1)/CGFloat(n)
                let rgb = colors[single ? colors.count/2 : i]
                context.fill(Path(CGRect(x:left,y:0,width:right-left,height:9)),with:.color(Color(plotRGB:rgb)))
            }
            let span = width*(1-2*scale.inset)
            let step = span >= (maxWidth+8)*4 ? 1 : span >= (maxWidth+8)*2 ? 2 : 4
            for j in stride(from:0,to:ticks.count,by:step) {
                let x = margin+width*scale.inset+span*CGFloat(j)/4
                context.fill(Path(CGRect(x:x-0.5,y:9,width:1,height:4)),with:.color(Theme.muted))
                context.draw(text[j],at:CGPoint(x:x,y:14),anchor:.top)
            }
        }.frame(height:30).accessibilityLabel(ticks.joined(separator:", "))
    }
}

struct MapChannelLegend: View {
    @ObservedObject var m: Workspace
    let scale: MapColorScale
    var body: some View {
        let channel = m.label(scale.channel)
        HStack(spacing:16) {
            VStack(alignment:.leading,spacing:2) {
                Text(channel).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(channel)
                Text(m.scaleName(scale.scale) + m.tr(" · All fitted events"," · 全部拟合事件")).supporting()
            }
            MapScaleBar(scale:scale).frame(width:460)
        }.frame(height:42)
            .help(m.tr("Ticks show channel values. Both plots use the same scale across all fitted tubes.",
                       "刻度为通道数值。两图共用全部拟合样本的色阶，切换样本或高亮时保持不变。"))
    }
}

struct MapResults: View {
    @ObservedObject var m: Workspace
    @State private var showGroups = false
    @State private var creatingGate = false
    let frame: Frame
    let map: LinkedMap
    let run: Embedding
    private var filter: MapFilter { map.filter }
    private var preview: Bool { run.details.count < run.details.available }
    private var highlights:[String] {
        let saved = run.source(m.project,highlight:nil)
        let first = run.options.indices[0]
        let names = ["All"] + saved.gatesFor(first).map(\.id) + m.project.gatesFor(first).map(\.id)
        var seen = Set<String>()
        return names.filter { name in
            seen.insert(name).inserted && (run.options.indices.allSatisfy{saved.hasPopulation(name,in:$0)} ||
                run.options.indices.allSatisfy{m.project.hasPopulation(name,in:$0)})
        }
    }
    private func channel(_ id: String) -> String {
        let c = frame.channels.first{$0.name == id}
        return c?.marker.isEmpty == false ? c!.marker : c?.displayName ?? id
    }
    private var top: some View {
        HStack(spacing:12) {
            Menu {
                ForEach((m.project.embeddings ?? []).indices,id:\.self) { i in
                    let item = m.project.embeddings![i]
                    Button("UMAP \(i+1) · \(m.gateLabel(item.options.parent)) · \(item.details.count.formatted())" +
                                       (item.current(m.project) ? "" : m.tr(" · Historical"," · 历史"))) {
                        m.displayMap(i)
                    }
                }
            } label: { Text("UMAP \(map.index+1)").font(.headline) }.fixedSize()
            Text(preview ? m.tr("Preview","抽样预览") : m.tr("Full","全量"))
                .font(.system(size:11.5,weight:.semibold)).foregroundStyle(preview ? Color.orange : Theme.green)
            Text(m.gateLabel(run.options.parent)).lineLimit(1)
            Text("\(run.details.count.formatted()) / \(run.details.available.formatted())").monospacedDigit().fixedSize()
            Spacer(minLength:0)
            Text(m.tr("\(run.options.features.count) channels","\(run.options.features.count) 个通道")).supporting()
                .help(run.options.features.joined(separator:", "))
            Text(String(format:"%.2f s",run.details.seconds)).supporting().monospacedDigit()
            Image(systemName:"info.circle").foregroundStyle(Theme.muted)
                .help("\(run.details.methodSummary) · \(run.details.preprocessing) · n_neighbors \(run.details.neighbors) · min_dist \(run.details.minDist) · \(run.details.epochs) epochs · Seed \(run.details.seed) · spread \(run.options.spread ?? 1) · learning_rate \(run.options.effectiveLearningRate) · negative_sample_rate \(run.options.negativeSampleRate ?? 5)")
        }.padding(.horizontal,17).frame(height:48)
    }
    private enum Scope:Hashable {case all, group(String), tube(Int)}
    private var scope:Binding<Scope> {
        Binding(get:{filter.tube.map(Scope.tube) ?? filter.group.map(Scope.group) ?? .all},set:{ choice in
            m.filterMap { f in
                f.tube = nil; f.group = nil
                switch choice {
                case .all:break
                case .tube(let i):f.tube = i
                case .group(let name):f.group = name
                }
            }
        })
    }
    private var names:[String] {Set(run.options.indices.map{map.sampleGroups[$0]}).sorted()}
    private var grouped:Bool {names.contains{!$0.isEmpty}}
    private var controls: some View {
        HStack(spacing:13) {
            Picker(m.tr("View","查看"),selection:scope) {
                Text(m.tr("All","全部")).tag(Scope.all)
                if grouped {
                    Section(m.tr("Groups","分组")) {
                        ForEach(names,id:\.self) {name in Text(m.groupLabel(name)).tag(Scope.group(name))}
                    }
                }
                Section(m.tr("Samples","样本")) {
                    ForEach(run.options.indices,id:\.self) { i in Text(frame.samples[i].label).tag(Scope.tube(i)) }
                }
            }
            Picker(m.tr("Color","着色"),selection:Binding(get:{filter.color},set:{value in m.filterMap{$0.color = value}})) {
                Text(m.tr("Sample","按样本")).tag("")
                if grouped {Text(m.tr("Group","按分组")).tag(MapFilter.byGroup)}
                if !map.clusterIDs.isEmpty {
                    Text(m.tr("Cluster","聚类簇")).tag(MapFilter.byCluster)
                }
                Section(m.tr("By channel","按通道")) {
                    ForEach(frame.channels) { c in Text(c.label).tag(c.name) }
                }
            }
            Picker(m.tr("Gate / brush","门或选区"),selection:Binding(get:{filter.gate},set:{value in m.filterMap{$0.gate = value}})) {
                Text(m.tr("Selection","当前选区")).tag(nil as String?)
                ForEach(highlights,id:\.self) { id in Text(m.gateLabel(id)).tag(Optional(id)) }
            }
            Button(m.tr("Clear","清除")) {
                if filter.gate != nil { m.filterMap { $0.gate = nil } } else { m.selectMap(nil) }
            }.disabled(!map.highlighting)
        }.padding(.horizontal,22).frame(height:Theme.bar)
    }
    private func axes(_ x: Bool) -> some View {
        let name = x ? filter.x : filter.y
        let signal = frame.channels.first{$0.name == name}?.role == "signal"
        return Menu {
            ForEach(frame.channels) { c in
                Button(c.label) {
                    m.filterMap { f in
                        if x { if c.name == f.y { f.y = f.x }; f.x = c.name }
                        else { if c.name == f.x { f.x = f.y }; f.y = c.name }
                    }
                }
            }
        } label: {
            Text((x ? "X   " : "Y   ") + channel(name)).fontWeight(.medium).lineLimit(1)
        }.help(name + (signal ? " · Logicle" : " · Linear"))
    }
    private func plot(original: Bool) -> some View {
        VStack(spacing:8) {
            HStack {
                if original { axes(true); axes(false) }
                else {
                    Text("UMAP 1 × UMAP 2").fontWeight(.medium)
                    AddMapButton(m:m)
                    Spacer()
                    if map.outside > 0 {
                        Button(m.tr("\(map.outside) outside · Show all","图外 \(map.outside) 个 · 全图")) {
                            m.filterMap { $0.extent = .full }
                        }.buttonStyle(.plain).font(.system(size:11)).foregroundStyle(.orange).fixedSize()
                    }
                    if run.details.count >= 40 {
                        MapExtentPicker(m:m,count:run.details.count,extent:filter.extent) {value in
                            m.filterMap { $0.extent = value }
                        }
                    }
                }
            }.frame(height:28)
            BrushPlot(image:original ? map.right : map.left) { area in m.selectMap(area,original:original) }
        }.frame(maxWidth:.infinity)
    }
    private func palette(_ hex: UInt32) -> Color {
        Color(.sRGB,red:Double(hex >> 16)/255,green:Double(hex >> 8 & 255)/255,blue:Double(hex & 255)/255)
    }
    private var groupChips:some View {
        let palette = map.groupPalette
        return ForEach(names,id:\.self) { name in
            let count = map.groupCounts(for:name)
            Button {scope.wrappedValue = filter.group == name ? .all : .group(name)} label: {
                HStack(spacing:7) {
                    Circle().fill(Color(plotRGB:palette[name]!)).frame(width:9,height:9)
                    Text(m.groupLabel(name)).lineLimit(1).frame(maxWidth:180)
                    Text(count.selected.formatted()+" / "+count.fitted.formatted()).monospacedDigit()
                }.padding(.horizontal,11).frame(height:30)
                    .background(filter.group == name ? Theme.pale : Theme.muted.opacity(0.07),in:Capsule())
            }.buttonStyle(.plain).help(m.groupLabel(name))
        }
    }
    private var counts: some View {
        ScrollView(.horizontal,showsIndicators:true) {
            HStack(spacing:12) {
                if filter.color == MapFilter.byGroup {groupChips}
                else {sampleChips}
            }.padding(.horizontal,16)
        }.frame(height:44)
    }
    private var sampleChips:some View {
        ForEach(run.options.indices,id:\.self) { i in
            Button {scope.wrappedValue = filter.tube == i ? .all : .tube(i)} label: {
                HStack(spacing:7) {
                    Circle().fill(filter.color.isEmpty ? palette(LinkedMap.tubes[i % LinkedMap.tubes.count]) : Theme.muted)
                        .frame(width:8,height:8)
                    Text(frame.samples[i].label).lineLimit(1).truncationMode(.middle).frame(maxWidth:185)
                    if map.highlighting { Text((map.counts[i] ?? 0).formatted() + " /").fontWeight(.semibold) }
                    Text((map.totals[i] ?? 0).formatted()).foregroundStyle(Theme.muted)
                }.monospacedDigit().padding(.horizontal,10).frame(height:32)
                    .background(filter.tube == i ? Theme.pale : Color.clear,in:RoundedRectangle(cornerRadius:7))
            }.buttonStyle(.plain).help(frame.samples[i].file)
        }
    }
    var body: some View {
        VStack(spacing:0) {
            top
            Divider()
            controls
            Divider()
            HStack(spacing:0) {
                MapHighlights(m:m,frame:frame,map:map,run:run)
                    .id(filter.channel.isEmpty ? filter.color : "channel")
                VStack(spacing:0) {
                    if let scale = map.rows.colorScale {
                        MapChannelLegend(m:m,scale:scale).padding(.horizontal,16)
                    }
                    HStack(spacing:16) { plot(original:false); plot(original:true) }
                        .padding(.horizontal,14).padding(.vertical,10)
                }
            }
            Divider()
            HStack {
                Text(m.tr("Drag on either plot to select linked events","在任一图上拖动框选，联动高亮事件"))
                Spacer()
                if filter.gate == nil,run.selection != nil {
                    Button(m.tr("Create child gate…","创建子门…")) {creatingGate = true}
                        .buttonStyle(ActionStyle(primary:true))
                        .disabled(!run.current(m.project) || map.selectedTubes.isEmpty)
                        .help(run.current(m.project) ? "" : m.tr("Recompute UMAP first","历史坐标需先重算 UMAP 才能创建子门"))
                        .sheet(isPresented:$creatingGate) {MapGateSheet(m:m,frame:frame,run:run,map:map)}
                }
                if map.highlighting && !map.groupTotals.isEmpty {
                    Button(m.tr("Selection by group","选区分群构成")) {showGroups = true}
                        .buttonStyle(.plain).foregroundStyle(Theme.green)
                        .popover(isPresented:$showGroups) { selectionGroups }
                }
                Text(preview ? m.tr("Selected / preview events","选中 / 预览事件") : m.tr("Selected / fitted events","选中 / 拟合事件"))
            }.supporting().padding(.horizontal,17).frame(height:36)
            counts
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
    }
    private var selectionGroups:some View {
        let n = map.groupCounts.values.reduce(0,+)
        let order = map.groupTotals.keys.sorted{(map.groupCounts[$0] ?? 0) > (map.groupCounts[$1] ?? 0)}
        return VStack(alignment:.leading,spacing:12) {
            Text(m.tr("Selection by group","选区分群构成") + " · \(n.formatted())").sectionHeading()
            Text(m.tr("Only events with coordinates in the displayed tubes.","仅统计当前显示样本中有坐标的事件。")).supporting()
            ScrollView {
                Grid(alignment:.trailing,horizontalSpacing:18,verticalSpacing:8) {
                    GridRow {
                        Text(m.tr("Group","群体")); Text(m.tr("Hits","命中"))
                        Text(m.tr("Of selection","占选区")); Text(m.tr("Of group","占本群"))
                    }.foregroundStyle(Theme.muted)
                    ForEach(order,id:\.self) { id in
                        let count = map.groupCounts[id] ?? 0
                        GridRow {
                            Text(id == 0 ? m.tr("Unassigned","未分簇") : m.project.cluster?.options.group(id-1) ?? "C\(id)")
                            Text(count.formatted())
                            Text(n == 0 ? "—" : percent(Double(count)*100/Double(n)))
                            Text(percent(Double(count)*100/Double(map.groupTotals[id]!)))
                        }
                    }
                }.monospacedDigit()
            }.frame(height:min(300,CGFloat(order.count+1)*26))
        }.padding(18).frame(width:410)
    }
}

struct BrushPlot: View {
    let image: CGImage
    let select: (CGRect) -> Void
    @State private var box: CGRect?
    private func area(_ value: DragGesture.Value, _ side: CGFloat) -> CGRect {
        let a = value.startLocation, b = value.location
        return CGRect(x:min(a.x,b.x),y:min(a.y,b.y),width:abs(a.x-b.x),height:abs(a.y-b.y))
            .intersection(CGRect(x:0,y:0,width:side,height:side))
    }
    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width,geo.size.height)
            Image(decorative:image,scale:1).resizable().interpolation(.high)
                .frame(width:side,height:side).border(Theme.border,width:0.7)
                .overlay(alignment:.topLeading) {
                    if let r = box, !r.isNull {
                        Rectangle().fill(Theme.green.opacity(0.08)).border(Theme.green,width:1.5)
                            .frame(width:r.width,height:r.height).offset(x:r.minX,y:r.minY)
                    }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance:3).onChanged { box = area($0,side) }.onEnded {
                    let r = area($0,side); box = nil
                    if r.width > 3, r.height > 3 { select(r.applying(CGAffineTransform(scaleX:1/side,y:1/side))) }
                })
                .position(x:geo.size.width/2,y:geo.size.height/2)
        }
    }
}

struct ClusterLegend: View {
    @ObservedObject var m: Workspace
    let map: LinkedMap
    var body: some View {
        HStack(spacing:13) {
            ForEach(Array(Set(map.clusterIDs)).sorted(),id:\.self) { i in
                let c = map.filter.legendColor(LinkedMap.clusterColor(i),cluster:i)
                HStack(spacing:4) {
                    Circle().fill(Color(red:Double(c >> 16)/255,green:Double(c >> 8 & 255)/255,blue:Double(c & 255)/255)).frame(width:9,height:9)
                    Text(i == 0 ? m.tr("Unassigned","未分簇") : m.project.cluster?.options.group(i-1) ?? "C\(i)")
                }
            }
        }.font(.system(size:12))
    }
}

struct MapExtentPicker:View {
    let m:Workspace, count:Int, extent:MapExtent
    var compact = false
    let change:(MapExtent)->Void
    private func extentLabel(_ extent:MapExtent) -> String {
        switch extent {
        case .automatic: return m.tr("Auto range","自动范围")
        case .full: return m.tr("Full range","全图")
        case .central998: return m.tr("Central 99.8%","中央 99.8%")
        case .central98: return m.tr("Central 98%","中央 98%")
        case .central95: return m.tr("Central 95%","中央 95%")
        }
    }
    private var choices:some View {
        Picker(m.tr("UMAP range","UMAP 范围"),selection:Binding(get:{extent},set:change)) {
            ForEach(MapExtent.allCases,id:\.self) { value in
                Text(extentLabel(value)).tag(value)
                    .disabled((value == .central998 && count < 1000) || (value == .central98 && count < 100))
            }
        }.labelsHidden()
    }
    var body:some View {
        if compact {
            Menu {choices.pickerStyle(.inline)} label: {
                Image(systemName:"scope").barIcon()
            }.quietMenu().fixedSize().help(m.tr("UMAP range","UMAP 范围")+" · "+extentLabel(extent))
        } else {
            choices.frame(width:125)
                .help(m.tr("Range per axis. Offscreen events remain in the analysis.",
                           "按各轴分位数取景，图外事件仍计入分析。"))
        }
    }
}
