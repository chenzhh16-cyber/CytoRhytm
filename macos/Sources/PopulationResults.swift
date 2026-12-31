import SwiftUI

private func groupColor(_ group:Int) -> Color {
    let value = LinkedMap.clusterColor(group+1)
    return Color(red:Double(value>>16)/255,green:Double(value>>8 & 255)/255,blue:Double(value & 255)/255)
}

private func fraction(_ n:Int,_ d:Int) -> String {
    if n > 0 && Double(n)*100/Double(max(d,1)) < 0.01 {return "<0.01%"}
    return d > 0 ? percent(100 * Double(n)/Double(d)) : "—"
}

struct PopulationResults: View {
    @ObservedObject var m: Workspace
    @ObservedObject var tasks: BackgroundCalculations
    let frame:Frame, run:ClusterRun, link:PopulationLink
    @State private var mode = 0
    @State private var sorting = 0
    @State private var editingThresholds = false
    @State private var explainingScale = false
    private var scale:HeatmapSettings.Scale {run.heatmap.scale}
    private var percentile:Bool {scale == .percentile}
    @State private var showValues = true
    @State private var save = false
    @State private var annotating = false
    @State private var annotationIndex = 0
    @State private var annotationText = ""
    @State private var rename = false
    @State private var name = ""
    @State private var newK = ""
    private var options:AnalysisOptions {run.options}
    private var markers:[String] {options.markers ?? options.features}
    private func markerName(_ name:String) -> String {
        guard let c = frame.channels.first(where:{$0.name == name}), !c.marker.isEmpty else {return name}
        return c.marker
    }
    private var f:PopulationFilter {link.filter}
    private enum Scope:Hashable {case all, group(String), tube(Int)}
    private var sampleGroups:[String] {
        let names = m.project.groupNames
        return Set(options.indices.map{names[$0]}).sorted()
    }
    private var grouped:Bool {sampleGroups.contains{!$0.isEmpty}}
    private var scope:Binding<Scope> {
        Binding(get:{f.tube.map(Scope.tube) ?? f.sampleGroup.map(Scope.group) ?? .all},set:{choice in
            m.refreshPopulation { filter in
                filter.sampleGroup = nil; filter.tube = nil
                switch choice {
                case .all:break
                case .group(let name):filter.sampleGroup = name
                case .tube(let i):filter.tube = i
                }
            }
        })
    }
    private var visibleRows:[SummaryRow] {
        guard let group = f.sampleGroup else {return run.result.rows}
        return run.result.rows.filter{link.sampleGroups[$0.index] == group}
    }
    private struct FrequencyColumn: Identifiable {
        let id:Int, label:String, detail:String, count:Int, sizes:[Int]
    }
    private var frequencies:[FrequencyColumn] {
        if f.bySampleGroup {
            let grouped = Dictionary(grouping:visibleRows) {link.sampleGroups[$0.index]}
            return grouped.keys.sorted().enumerated().map { i, name in
                let rows = grouped[name]!
                let counts = (0..<options.k).map { j in rows.reduce(0){$0+($1.sizes?[j] ?? 0)} }
                return FrequencyColumn(id:i,label:m.groupLabel(name),detail:m.tr("Pooled parent events","分组内合计父门事件"),
                                       count:rows.reduce(0){$0+$1.count},sizes:counts)
            }
        }
        return visibleRows.map { row in
            FrequencyColumn(id:row.index,label:frame.samples[row.index].label,detail:frame.samples[row.index].file,
                            count:row.count,sizes:row.sizes ?? Array(repeating:0,count:options.k))
        }
    }
    private var total:Int {link.counts.reduce(0,+)}
    private var selected:Int {f.groups.reduce(0){$0+link.counts[$1]}}
    private var comparison:Bool {f.gate != nil || m.project.clusterReference != nil}
    private var refName:String {
        if let gate = f.gate {return gate}
        guard let ref = m.project.clusterReference, let item = m.project.clusterRuns?.first(where:{$0.id == ref.run}) else {return m.tr("None","无")}
        return item.name + " · " + ref.groups.sorted().map(item.options.group).joined(separator:"+")
    }
    private var commonGates:[String] {
        frame.samples[options.indices[0]].stats.map(\.id).filter { name in
            name != "All" && options.indices.allSatisfy { i in frame.samples[i].stats.contains{$0.id == name} }
        }
    }
    private var summary:String {
        let training = run.result.training ?? run.result.rows.reduce(0){$0 + $1.count}
        return m.tr("Trained on \(training.formatted())","训练 \(training.formatted())") + " · \(options.features.count) " + m.tr("channels","个通道")
    }
    private func select(_ j:Int,marker:String? = nil) {
        if marker != nil {mode = 2}
        let mods = (m.workbenchWindow as? WorkbenchWindow)?.clickModifiers ?? NSEvent.modifierFlags
        let rows = order
        m.refreshPopulation { $0.select(j,order:rows,shift:mods.contains(.shift),command:mods.contains(.command),marker:marker) }
    }
    private var controls:some View {
        HStack(spacing:13) {
            Picker(m.tr("View","查看"),selection:scope) {
                Text(m.tr("All","全部")).tag(Scope.all)
                if grouped {
                    Section(m.tr("Groups","分组")) {
                        ForEach(sampleGroups,id:\.self){name in Text(m.groupLabel(name)).tag(Scope.group(name))}
                    }
                }
                Section(m.tr("Samples","样本")) {
                    ForEach(options.indices,id:\.self){i in Text(frame.samples[i].label).tag(Scope.tube(i))}
                }
            }.frame(maxWidth:180)
            if grouped {
                Picker(m.tr("Color","着色"),selection:Binding(get:{f.bySampleGroup},set:{value in
                    m.refreshPopulation{$0.bySampleGroup = value}
                })) {
                    Text(m.tr("Cluster","聚类簇")).tag(false)
                    Text(m.tr("Group","按分组")).tag(true)
                }.fixedSize()
            }
            Menu {
                Button(m.tr("Clear reference","清除参照")) {m.refreshPopulation(pin:false)}
                if m.project.clusterReference != nil {
                    Button(m.tr("Pinned groups","已固定的群体")) {m.refreshPopulation{$0.gate = nil}}
                }
                Divider()
                if !link.source.isEmpty {
                    ForEach(commonGates,id:\.self) {id in Button(id){m.refreshPopulation{$0.gate = id}} }
                }
            } label: {
                Text(m.tr("Compare · ","参照 · ") + refName).lineLimit(1)
            }.frame(maxWidth:215).disabled(link.source.isEmpty && m.project.clusterReference == nil).help(refName)
            if options.isSOM {
                Divider().frame(height:18)
                Text("K")
                TextField("K",text:$newK).frame(width:39).textFieldStyle(.roundedBorder)
                Button(m.tr("Recut","重切元簇")) {m.recut(Int(newK) ?? options.k)}
                    .disabled(!run.current(m.project) || !(2...min(64,run.result.nodeCounts?.count ?? 64)).contains(Int(newK) ?? 0) || Int(newK) == options.k)
                    .help(m.tr("Reuse SOM nodes and add a new result","复用原网格，新增一版分群结果"))
            }
            Spacer(minLength:1)
            CellSuggestionMenu(m:m,run:run)
            Text(summary).supporting().lineLimit(1).help(options.features.joined(separator:", "))
            Button {name = run.name; rename = true} label: {Image(systemName:"info.circle").barIcon()}
                .buttonStyle(.plain).popover(isPresented:$rename) { details }
        }.padding(.horizontal,16).frame(height:43)
    }
    private var details:some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                TextField(m.tr("Name","分析名称"),text:$name).textFieldStyle(.roundedBorder)
                Button(m.tr("Rename","重命名")) {m.renameClustering(name); rename = false}
                    .disabled(name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || name.count>48)
            }
            Text("CytoRhytm · \(options.method) · K \(options.k)").sectionHeading()
            if let groups = options.mergedGroups, let first = groups.first {
                Text(m.tr("Merged across all samples","全部样本合并") + " · " +
                     groups.map(options.group).joined(separator:" + ") + " → " + options.group(first))
                    .fixedSize(horizontal:false,vertical:true)
            }
            Text(summary + " · Seed \(options.seed ?? 42)")
            if let model = run.result.model {Text("\(model.side) × \(model.side) · " + (options.metaMode == .standard
                ? m.tr("Standard · Consensus × 100","标准 · 共识聚类 × 100")
                : m.tr("Fast · Average linkage","快速 · 平均连接层次聚类")))}
            Text("\(options.epochs ?? 30) " + m.tr("epochs","轮") + " · " + (options.transform ?? "logicle") + (options.standardize == false ? "" : " · Z-score"))
            Text(options.features.map(m.label).joined(separator:", ")).fixedSize(horizontal:false,vertical:true)
            if let scores = run.result.agreement {
                Text(m.tr("Seed agreement · ARI ","随机种子一致性 · ARI ") + scores.map{String(format:"%.4f",$0)}.joined(separator:", "))
            }
            Text(run.result.backend ?? "K-means++").supporting()
        }.padding(18).frame(width:350)
    }
    private func axis(_ title:String,_ key:WritableKeyPath<PopulationFilter,String>) -> some View {
        Menu {
            ForEach(frame.channels) { c in
                Button(c.label) {
                    m.refreshPopulation { filter in
                        let other:WritableKeyPath<PopulationFilter,String> = title == "X" ? \.y : \.x
                        if filter[keyPath:other] == c.name {filter[keyPath:other] = filter[keyPath:key]}
                        filter[keyPath:key] = c.name
                    }
                }
            }
        } label: {Text(title+"  "+markerName(f[keyPath:key])).lineLimit(1)}
            .help(m.label(f[keyPath:key]) + m.tr(" · Signals shown in Logicle"," · 信号使用 Logicle 显示"))
    }
    private func bitmap(_ image:CGImage?,_ message:String) -> some View {
        ZStack {
            if let image {
                Image(decorative:image,scale:1).resizable().scaledToFit()
                    .overlay(Rectangle().stroke(Theme.grid))
            } else {Text(message).supporting().multilineTextAlignment(.center)}
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
    }
    private var plots:some View {
        HStack(spacing:14) {
            if let index = m.project.embeddingIndex {
                VStack(spacing:7) {
                    HStack {
                        Menu {
                            ForEach((m.project.embeddings ?? []).indices,id:\.self) {i in
                                let item = m.project.embeddings![i]
                                Button("UMAP \(i+1) · \(m.gateLabel(item.options.parent)) · \(item.details.count.formatted())" +
                                       (item.current(m.project) ? "" : m.tr(" · Historical"," · 历史"))) {
                                    m.refreshPopulation(map:item.id)
                                }
                            }
                        } label: {Text("UMAP \(index+1)")}.fixedSize()
                        if link.embedding != nil, let map = m.project.embeddings?[index] {
                            AddMapButton(m:m)
                            MapExtentPicker(m:m,count:map.details.count,extent:f.extent,compact:true) {value in
                                m.refreshPopulation{$0.extent = value}
                            }
                        }
                        Spacer(minLength:2)
                        VStack(alignment:.trailing,spacing:0) {
                            Text((f.groups.isEmpty ? "" : link.highlighted.formatted()+" / ")+link.mapped.formatted())
                                .supporting().monospacedDigit().help(m.tr("Matched coordinates","有匹配坐标的事件数"))
                            if link.outside > 0 {
                                Button(m.tr("\(link.outside) outside · Show all","图外 \(link.outside) 个 · 全图")) {
                                    m.refreshPopulation{$0.extent = .full}
                                }.buttonStyle(.plain).font(.system(size:11)).foregroundStyle(.orange)
                            }
                        }.lineLimit(1).minimumScaleFactor(0.8)
                    }.frame(height:26)
                    bitmap(link.embedding,m.tr("No matched events","没有匹配的坐标"))
                }.frame(maxWidth:.infinity)
                Divider()
            }
            VStack(spacing:7) {
                HStack { axis("X",\.x); axis("Y",\.y) }.frame(height:26)
                bitmap(link.scatter,m.tr("No matched events","没有匹配的事件"))
            }.frame(maxWidth:.infinity)
            Divider()
            VStack(spacing:7) {
                HStack {
                    Picker("",selection:$mode) {
                        if options.isSOM { Text(m.tr("SOM grid","SOM 网格")).tag(0); Text(m.tr("Spanning tree","最小生成树")).tag(1) }
                        Text(m.tr("Distribution","通道分布")).tag(2)
                        Text(m.tr("By tube","逐管占比")).tag(3)
                    }.labelsHidden().frame(maxWidth:148)
                    if mode == 2 {
                        Picker("",selection:Binding(get:{f.marker},set:{value in m.refreshPopulation{$0.marker = value}})) {
                            ForEach(markers,id:\.self) {marker in Text(m.label(marker)).tag(marker)}
                        }.labelsHidden()
                    } else {
                        Spacer(minLength:0)
                        if let nodes = run.result.nodeCounts, mode < 2 {
                            Text(m.tr("All · \(nodes.count) nodes","全部 · \(nodes.count) 个节点")).supporting()
                        }
                    }
                }.frame(height:26)
                if mode < 2, let model = run.result.model {
                    NodeChart(result:run.result,side:model.side,groups:f.groups,tree:mode == 1,toggle:{ select($0) })
                        .help(m.tr("All tubes · size reflects event count · click to select a metacluster","全部样本 · 大小表示事件数 · 点击选择元簇"))
                } else if mode == 3 { tubeBars }
                else if link.source.isEmpty {bitmap(nil,m.tr("Compensation has changed","补偿已变化，分布图已停用"))}
                else { distribution }
            }.frame(maxWidth:.infinity)
        }.padding(.horizontal,18).padding(.vertical,10)
    }
    private var tubeBars:some View {
        ScrollView {
            VStack(spacing:10) {
                ForEach(visibleRows,id:\.index) { row in
                    let n = f.groups.reduce(0){$0+(row.sizes?[$1] ?? 0)}
                    HStack {
                        Text(frame.samples[row.index].label).lineLimit(1).frame(width:94,alignment:.leading)
                        GeometryReader { g in
                            Capsule().fill(Theme.grid).overlay(alignment:.leading) {
                                Capsule().fill(Theme.green).frame(width:g.size.width*CGFloat(n)/CGFloat(max(1,row.count)))
                            }
                        }.frame(height:7)
                        Text(fraction(n,row.count)).monospacedDigit().frame(width:64,alignment:.trailing)
                    }
                }
                if f.groups.isEmpty {Text(m.tr("Select a group below","请在下方选择群体")).supporting()}
            }.padding(.top,12)
        }
    }
    private var distribution:some View {
        VStack {
            Canvas {ctx,size in
                for series in 0..<2 {
                    let values = series == 0 ? zip(link.parentHistogram,link.histogram).map(-) : link.histogram
                    let high = max(1,values.max() ?? 0)
                    var path = Path()
                    path.move(to:CGPoint(x:0,y:size.height))
                    for (i,n) in values.enumerated() {
                        path.addLine(to:CGPoint(x:size.width*(CGFloat(i)+0.5)/CGFloat(values.count),y:size.height*(1-CGFloat(n)/CGFloat(high))))
                    }
                    path.addLine(to:CGPoint(x:size.width,y:size.height))
                    let color = series == 0 ? Theme.muted : Theme.green
                    ctx.fill(path,with:.color(color.opacity(0.18))); ctx.stroke(path,with:.color(color),lineWidth:1.5)
                }
            }.padding(.top,8)
            HStack {
                Text(m.tr("Remainder","其余事件")).foregroundStyle(Theme.muted)
                Text(m.tr("Selected","所选群体")).foregroundStyle(Theme.green)
                Spacer()
                Text(m.tr("Peak scaled","峰值归一")).supporting()
            }.font(.system(size:12))
        }
    }
    private var selectedBar:some View {
        HStack(spacing:10) {
            Text(m.tr("Phenotypes","表型热图")).sectionHeading()
            Picker("",selection:$sorting) {
                Text(m.tr("Group","群编号")).tag(0)
                Text(m.tr("Event count ↓","群内事件数 ↓")).tag(1)
                if comparison {Text(m.tr("Overlap ↓","交集数 ↓")).tag(2)}
            }.labelsHidden().frame(width:122)
                .help(m.tr("Sort rows by group, event count or overlap. Colors stay the same.","按群编号、群内事件数或交集数排列行，颜色保持不变。"))
            Button(m.tr("Select all","全选")) {m.refreshPopulation{$0.selectGroups(Set(0..<options.k))}}
                .buttonStyle(.plain).foregroundStyle(Theme.green).disabled(f.groups.count == options.k)
                .help(m.tr("Select all groups (⌘A)","全选群体（⌘A）"))
            Button(m.tr("Clear","清空")) {m.refreshPopulation{$0.selectGroups([])}}
                .buttonStyle(.plain).foregroundStyle(Theme.green).disabled(f.groups.isEmpty)
            if f.groups.isEmpty {
                Text(m.tr("⌘ multi-select · Shift range","⌘ 多选 · Shift 连选")).supporting().lineLimit(1)
            } else {
                Text("\(selected.formatted()) / \(total.formatted()) · \(fraction(selected,total))").monospacedDigit().lineLimit(1)
            }
            Spacer(minLength:2)
            dataMenu(csv:false)
            dataMenu(csv:true)
            Divider().frame(height:17)
            Button(m.tr("Merge clusters","合并分群")) {m.mergeClusters()}
                .disabled(f.groups.count < 2 || m.training || !run.current(m.project) || tasks.contains(.population))
                .help(m.tr("Merge selected clusters across all samples into a new result. Keep the original.",
                           "在全部参与样本中合并选中的群体，新增一版结果，保留原分群。"))
            Button(m.tr("Pin as reference","固定为参照")) {m.refreshPopulation(pin:true)}
                .disabled(f.groups.isEmpty || tasks.contains(.population))
            Button {save = true} label: {
                Label(m.tr("Create child gate…","创建子门…"),systemImage:"plus")
            }.buttonStyle(ActionStyle(primary:true)).disabled(f.groups.isEmpty || !run.current(m.project) || tasks.contains(.population))
                .help(m.tr("Combine selected groups into one gate under ","将选中的群体合成一个子门，放在 ") + m.gateLabel(options.parent))
                .sheet(isPresented:$save) { ChildGateDialog(m:m,frame:frame,run:run,f:f) }
        }.padding(.horizontal,16).frame(height:47).background(Theme.background)
    }
    private var order:[Int] {
        let list = Array(0..<options.k)
        switch sorting {
        case 1:return list.sorted{link.counts[$0] > link.counts[$1]}
        case 2:return list.sorted{link.hits[$0] > link.hits[$1]}
        default:return list
        }
    }
    private func transfer(_ metric:PhenotypeHeatmap.Metric, csv:Bool, selectedOnly:Bool) {
        let groups = order.filter{!selectedOnly || f.groups.contains($0)}
        let table = link.heatmap.table(metric,run:run,headers:markers.map(m.label),groups:groups,csv:csv)
        if csv {m.exportHeatmap(table,name:metric.name(scale))}
        else {m.copyHeatmap(table)}
    }
    private func dataMenu(csv:Bool) -> some View {
        Menu {
            ForEach([false,true],id:\.self) { subset in
                Section(subset ? m.tr("Selected groups","所选群体") : m.tr("All groups","全部群体")) {
                    Button(m.tr("Linear medians","线性中位数")) {transfer(.linear,csv:csv,selectedOnly:subset)}
                    Button(m.tr("Current color values (0–1)","当前色阶值（0–1）")) {transfer(.colors,csv:csv,selectedOnly:subset)}
                }.disabled(subset && f.groups.isEmpty)
            }
        } label: {
            Label(csv ? m.tr("CSV","导出 CSV") : m.tr("Copy","复制"),systemImage:csv ? "square.and.arrow.up" : "doc.on.doc")
        }.quietMenu().fixedSize().help(csv ? m.tr("Export heatmap","导出热图数值") :
            m.tr("Copy heatmap · ⌘C copies selected medians or all if no selection","复制热图 · ⌘C 复制所选群体中位数，未选择时复制全部"))
    }
    private func heatColor(_ value:Double) -> Color {
        HeatmapStrip.color(value,percentile:percentile)
    }
    private func heatCells(_ j:Int,colors:[Double]) -> some View {
        let keys = markers
        let strip = HeatmapStrip(medians:link.heatmap.medians[j],colors:colors,count:keys.count,
                                 highlighted:mode == 2 ? keys.firstIndex(of:f.marker) : nil,
                                 percentile:percentile,showValues:showValues)
        func label(_ i:Int) -> String {
            guard strip.hasValue(i) else {return run.displayGroup(j) + " · " + m.label(keys[i]) + " —"}
            let threshold = scale == .background ? "\n" + m.tr("Negative threshold ","阴性阈值 ") + String(run.heatmap.thresholds[keys[i]] ?? 0) : ""
            return m.label(keys[i]) + " · " + run.displayGroup(j) + "\n" +
                m.tr("Linear median ","线性中位数 ") + String(strip.medians[i]) + threshold + "\n" +
                scale.title(m) + String(format:"  %.4g",strip.colors[i])
        }
        func click(_ i:Int) {select(j,marker:strip.hasValue(i) ? keys[i] : nil)}
        return strip.equatable()
            .frame(width:strip.width,height:HeatmapStrip.height)
            .overlay(HeatmapPointer(strip:strip,workspace:m,label:label,select:click))
            .accessibilityRepresentation {
                HStack(spacing:HeatmapStrip.gap) {
                    ForEach(keys.indices,id:\.self) { i in
                        Button(label(i)) {click(i)}.frame(width:HeatmapStrip.cellWidth,height:HeatmapStrip.height)
                    }
                }
            }
    }
    private func header(_ columns:[FrequencyColumn]) -> some View {
        HStack(spacing:HeatmapStrip.gap) {
            Text(m.tr("Group","群体")).frame(width:run.groupAnnotations == nil ? 66 : 165,alignment:.leading)
            Text(m.tr("Events","事件数")).frame(width:76,alignment:.trailing)
            Text(m.tr("Parent %","占父门")).frame(width:72,alignment:.trailing)
            if link.embedding != nil {Text("UMAP N").frame(width:69,alignment:.trailing)}
            if comparison {
                Text(m.tr("Overlap","交集")).frame(width:68)
                Text(m.tr("Of ref.","占参照")).frame(width:68)
                Text(m.tr("Of group","占本群")).frame(width:68)
                Text("Jaccard").frame(width:68)
            }
            ForEach(markers,id:\.self) { marker in
                Button { mode = 2; m.refreshPopulation{$0.marker = marker} } label: {
                    Text(markerName(marker))
                        .lineLimit(1).truncationMode(.middle).frame(width:HeatmapStrip.cellWidth)
                        .foregroundStyle(mode == 2 && marker == f.marker ? Theme.green : Theme.ink)
                }.buttonStyle(.plain).help(m.label(marker) + (options.features.contains(marker) ? "" : m.tr(" · profile only"," · 仅展示")))
            }
            ForEach(columns) { column in
                Text(column.label).lineLimit(1).frame(width:92).help(column.detail)
            }
        }.font(.system(size:12,weight:.medium)).foregroundStyle(Theme.muted).frame(height:29)
    }
    private func row(_ j:Int, colors:[Double], columns:[FrequencyColumn]) -> some View {
        let count = link.counts[j], active = m.requestedFilter(link).groups.contains(j)
        return HStack(spacing:HeatmapStrip.gap) {
            Button {select(j)} label: {
                HStack(spacing:HeatmapStrip.gap) {
                    HStack(spacing:6) {
                        Circle().fill(groupColor(j)).frame(width:10,height:10)
                        Text(verbatim:run.displayGroup(j)).fontWeight(.medium).lineLimit(1).help(run.displayGroup(j))
                        if active { Image(systemName:"checkmark").foregroundStyle(Theme.green) }
                    }.frame(width:run.groupAnnotations == nil ? 66 : 165,alignment:.leading)
                    Text(count.formatted()).frame(width:76,alignment:.trailing)
                    Text(fraction(count,total)).frame(width:72,alignment:.trailing)
                    if link.embedding != nil {Text(link.preview[j].formatted()).frame(width:69,alignment:.trailing)}
                    if comparison {
                        let n = link.hits[j], c = link.comparable[j]
                        Text(n.formatted()).frame(width:68)
                        Text(fraction(n,link.totalReference)).frame(width:68)
                        Text(fraction(n,c)).frame(width:68)
                        Text(fraction(n,c+link.totalReference-n)).frame(width:68)
                    }
                }.frame(height:28).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
            heatCells(j,colors:colors)
            ForEach(columns) { row in
                Button {select(j)} label: {
                    Text(fraction(row.sizes[j],row.count)).frame(width:92,height:28).contentShape(Rectangle())
                }.buttonStyle(.plain).help("\(row.sizes[j]) / \(row.count)")
            }
        }.font(.system(size:12)).monospacedDigit().frame(height:28)
            .background(active ? Theme.pale : Theme.surface)
            .contextMenu {
                if options.isSOM {
                    Button(m.tr("Name group…","添加或修改群名称…")) {
                        annotationIndex = j
                        annotationText = run.groupAnnotations?[j] ?? ""
                        annotating = true
                    }.disabled(m.busy != nil || m.importing)
                }
            }
            .overlay(alignment:.leading) {if active {Rectangle().fill(Theme.green).frame(width:3).offset(x:-6).allowsHitTesting(false)}}
    }
    private var table:some View {
        let colors = link.heatmap.colors(run.heatmap,markers:markers)
        let columns = frequencies
        return ScrollView([.vertical,.horizontal]) {
            LazyVStack(alignment:.leading,spacing:1,pinnedViews:[.sectionHeaders]) {
                Section {
                    ForEach(order,id:\.self) { j in row(j,colors:colors[j],columns:columns) }
                } header: {header(columns).background(Theme.surface)}
            }.padding(.horizontal,18)
        }.alert(options.group(annotationIndex),isPresented:$annotating) {
            TextField(m.tr("Optional name","可选名称"),text:$annotationText)
            Button(m.tr("Cancel","取消"),role:.cancel) {}
            Button(m.tr("Save","保存")) {m.annotateGroup(run.id,annotationIndex,annotationText)}
        } message: {
            Text(m.tr("The group ID is kept in figures. Clear the name to show only the ID.","导出图保留原群编号。清空名称后只显示编号。"))
        }
    }
    private func changeScale(_ choice:HeatmapSettings.Scale) {
        var next = run.heatmap
        if choice == .background && next.thresholds.isEmpty {
            editingThresholds = true
            return
        }
        next.scale = choice
        m.setHeatmap(next,for:run.id)
    }
    private var legend:some View {
        HStack(spacing:10) {
            Picker(m.tr("Scale","色阶"),selection:Binding(get:{scale},set:changeScale)) {
                ForEach(HeatmapSettings.Scale.allCases,id:\.self) { choice in
                    Text(choice.title(m)).tag(choice)
                }
            }.labelsHidden().pickerStyle(.segmented).fixedSize().controlSize(.small)
            Button {explainingScale = true} label: {Image(systemName:"info.circle")}
                .buttonStyle(.plain).help(m.tr("How colors are calculated","色阶计算方式"))
                .popover(isPresented:$explainingScale) {
                    VStack(alignment:.leading,spacing:8) {
                        Text(scale.title(m)).sectionHeading()
                        Text(scale.explanation(m,transform:m.scaleName(options.transform ?? "logicle")))
                        Text(m.tr("Numbers are pooled linear medians. Selecting a tube or groups keeps the same color scale.",
                                  "格内数字为全部参与样本的线性群中位数。切换单管或选群不改变色阶。")).supporting()
                    }.fixedSize(horizontal:false,vertical:true).padding(16).frame(width:320)
                }
            Button {editingThresholds = true} label: {
                Label(m.tr("Thresholds…","阴性阈值…"),systemImage:"slider.horizontal.3")
            }.buttonStyle(.plain).foregroundStyle(Theme.green).fixedSize()
                .sheet(isPresented:$editingThresholds) {
                    HeatmapThresholdEditor(m:m,run:run,heatmap:link.heatmap)
                }
            Divider().frame(height:14)
            if !percentile {
                HStack(spacing:4) {
                    Rectangle().fill(Theme.grid).frame(width:13,height:10)
                    Text(scale == .background ? m.tr("≤ threshold","≤ 阈值") : "≤ 0")
                }
            }
            HStack(spacing:6) {
                Text(percentile ? "P1" : m.tr("Low","低"))
                LinearGradient(colors:[heatColor(percentile ? 0 : 0.001),heatColor(0.5),heatColor(1)],
                               startPoint:.leading,endPoint:.trailing).frame(width:64,height:9)
                Text(percentile ? "P99" : m.tr("Column max","列最高"))
            }.fixedSize()
            Toggle(m.tr("Pooled medians","全部样本中位数"),isOn:$showValues)
                .toggleStyle(.checkbox).fixedSize().help(m.tr("Show pooled linear medians","显示全部样本的线性群中位数"))
            Spacer(minLength:0)
            ViewThatFits(in:.horizontal) {
                Text(f.bySampleGroup ? m.tr("Group % of pooled parent","各组显示占组内父门总数的比例")
                                    : m.tr("Tube columns show % of parent","各管显示占父门比例")).fixedSize()
                Color.clear.frame(width:0,height:1)
            }
        }.supporting().padding(.horizontal,17).frame(height:38)
    }
    var body:some View {
        VStack(spacing:0) {
            controls
            if f.bySampleGroup, grouped {
                let colors = link.groupPalette
                ScrollView(.horizontal,showsIndicators:false) {
                    HStack(spacing:16) {
                        ForEach(sampleGroups,id:\.self) {name in
                            Button {scope.wrappedValue = f.sampleGroup == name ? .all : .group(name)} label: {
                                HStack(spacing:5) {
                                    Circle().fill(Color(plotRGB:colors[name] ?? 0x89959e)).frame(width:9,height:9)
                                    Text(m.groupLabel(name)).fontWeight(f.sampleGroup == name ? .bold : .regular)
                                }
                            }.buttonStyle(.plain)
                        }
                    }.padding(.horizontal,18)
                }.frame(height:23)
            }
            Divider()
            GeometryReader { g in
                VStack(spacing:0) {
                    plots.frame(height:max(161,g.size.height*0.53))
                    Divider()
                    selectedBar
                    if comparison {
                        let included = link.comparable.reduce(0,+)
                        let n = f.groups.reduce(0){$0+link.hits[$1]}, c = f.groups.reduce(0){$0+link.comparable[$1]}
                        HStack {
                            Text(m.tr("Comparable \(included) · excluded \(total-included) · reference \(link.totalReference)",
                                      "共同比较 \(included) · 排除 \(total-included) · 参照 \(link.totalReference)"))
                            if !f.groups.isEmpty {
                                Text(m.tr("Overlap \(n)","交集 \(n)") + " · Jaccard " + fraction(n,c+link.totalReference-n))
                            }
                            Spacer()
                            Button(m.tr("Clear reference","清除参照")) {sorting = 0; m.refreshPopulation(pin:false)}.buttonStyle(.plain).foregroundStyle(Theme.green)
                        }.padding(.horizontal,17).frame(height:25).font(.system(size:12))
                    }
                    table
                    legend
                }
            }
        }.onAppear {newK = String(options.k); mode = options.isSOM ? 0 : 2}
        .onChange(of:m.copyHeatmapRequest) { _,_ in transfer(.linear,csv:false,selectedOnly:!f.groups.isEmpty) }
    }
}

// Row selection changes the background, so it needn't redraw the markers.
private struct HeatmapStrip:View,Equatable {
    let medians, colors:[Double]
    let count:Int, highlighted:Int?
    let percentile, showValues:Bool
    static let cellWidth:CGFloat = 76, gap:CGFloat = 4, height:CGFloat = 24
    static let step = cellWidth + gap
    var width:CGFloat {max(0,CGFloat(count)*Self.step-Self.gap)}
    static func cell(_ index:Int) -> CGRect {
        CGRect(x:CGFloat(index)*step,y:0,width:cellWidth,height:height)
    }
    static func color(_ value:Double, percentile:Bool) -> Color {
        if !percentile {
            if value <= 0 {return Theme.grid}
            return Color(red:1-0.24*value,green:0.95-0.74*value,blue:0.79-0.65*value)
        }
        let d = abs(value-0.5)*2
        return value < 0.5 ? Color(red:0.95-0.73*d,green:0.96-0.46*d,blue:0.96-0.35*d)
                           : Color(red:0.97-0.08*d,green:0.96-0.59*d,blue:0.93-0.69*d)
    }
    func hasValue(_ i:Int) -> Bool {medians.indices.contains(i) && colors.indices.contains(i)}
    var body:some View {
        Canvas { context,_ in
            for i in 0..<count {
                let rect = Self.cell(i)
                let center = CGPoint(x:rect.midX,y:rect.midY)
                guard hasValue(i) else {
                    context.draw(Text("—").font(.system(size:12)),at:center)
                    continue
                }
                let value = colors[i]
                context.fill(Path(rect),with:.color(Self.color(value,percentile:percentile)))
                if showValues {
                    let light = percentile ? value < 0.1 : value > 0.69
                    let text = Text(String(format:"%.5g",medians[i])).font(.system(size:11).monospacedDigit())
                        .foregroundColor(light ? .white : Theme.ink)
                    context.draw(text,at:center)
                }
                if i == highlighted {
                    context.stroke(Path(rect.insetBy(dx:0.65,dy:0.65)),with:.color(Theme.ink),lineWidth:1.3)
                }
            }
        }.environment(\.colorScheme,.light)
    }
}

// Keep the actions current even when the drawing is unchanged (e.g. after
// sorting). Defer tooltip formatting and menu creation until interaction.
private struct HeatmapPointer:NSViewRepresentable {
    let strip:HeatmapStrip
    let workspace:Workspace
    let label:(Int)->String
    let select:(Int)->Void

    final class Surface:NSView,NSViewToolTipOwner {
        var handlers:HeatmapPointer?
        private var pressed:Int?
        private var columnCount = 0
        func update(_ next:HeatmapPointer) {
            handlers = next
            guard columnCount != next.strip.count else {return}
            pressed = nil
            removeAllToolTips()
            columnCount = next.strip.count
            for i in 0..<columnCount {addToolTip(HeatmapStrip.cell(i),owner:self,userData:nil)}
        }
        private func index(at point:NSPoint) -> Int? {
            guard bounds.contains(point) else {return nil}
            let i = Int(point.x / HeatmapStrip.step)
            return i < columnCount && HeatmapStrip.cell(i).contains(point) ? i : nil
        }
        func view(_ view:NSView,stringForToolTip tag:NSView.ToolTipTag,point:NSPoint,
                  userData:UnsafeMutableRawPointer?) -> String {
            guard let i = index(at:point),let handlers,handlers.strip.hasValue(i) else {return ""}
            return handlers.label(i)
        }
        override func mouseDown(with event:NSEvent) {
            pressed = index(at:convert(event.locationInWindow,from:nil))
        }
        override func mouseUp(with event:NSEvent) {
            defer {pressed = nil}
            guard let pressed, pressed == index(at:convert(event.locationInWindow,from:nil)) else {return}
            handlers?.select(pressed)
        }
        override func menu(for event:NSEvent) -> NSMenu? {
            guard let i = index(at:convert(event.locationInWindow,from:nil)),
                  let handlers, handlers.strip.hasValue(i) else {return super.menu(for:event)}
            let menu = NSMenu(), m = handlers.workspace
            func add(_ title:String,_ value:Double) {
                let item = menu.addItem(withTitle:title,action:#selector(copyValue(_:)),keyEquivalent:"")
                item.target = self
                item.representedObject = String(value)
            }
            add(m.tr("Copy linear median","复制线性中位数"),handlers.strip.medians[i])
            add(m.tr("Copy color value","复制色阶值"),handlers.strip.colors[i])
            return menu
        }
        @objc private func copyValue(_ item:NSMenuItem) {
            if let value = item.representedObject as? String {handlers?.workspace.copyHeatmap(value)}
        }
    }
    func makeNSView(context:Context) -> Surface {Surface()}
    func updateNSView(_ view:Surface,context:Context) {view.update(self)}
}

private struct NodeChart:View {
    let result:AnalysisResult, side:Int, groups:Set<Int>, tree:Bool
    let toggle:(Int)->Void

    // Use the SOM grid as a fixed layout for both views so the same node stays under the pointer.
    var body:some View {
        GeometryReader { g in
            let w = min(g.size.width,g.size.height)
            let cell = w/CGFloat(side)
            let counts = result.nodeCounts ?? [], labels = result.nodeGroups ?? []
            let peak = CGFloat(max(1,counts.max() ?? 1))
            Canvas {ctx,_ in
                func center(_ i:Int) -> CGPoint {
                    CGPoint(x:(CGFloat(i%side)+0.5)*cell,y:(CGFloat(i/side)+0.5)*cell)
                }
                if tree {
                    for pair in result.edges ?? [] {
                        var path = Path()
                        path.move(to:center(pair[0])); path.addLine(to:center(pair[1]))
                        ctx.stroke(path,with:.color(Theme.muted.opacity(0.55)),lineWidth:1.2)
                    }
                }
                for i in counts.indices {
                    let color = groupColor(labels[i])
                    let selected = groups.isEmpty || groups.contains(labels[i])
                    let r = cell*(0.07+0.36*sqrt(CGFloat(counts[i])/peak))
                    let p = center(i)
                    let dot = Path(ellipseIn:CGRect(x:p.x-r,y:p.y-r,width:2*r,height:2*r))
                    if counts[i] == 0 {ctx.stroke(dot,with:.color(Theme.border),lineWidth:1)}
                    else {ctx.fill(dot,with:.color(selected ? color : Theme.grid))}
                }
            }.frame(width:w,height:w).contentShape(Rectangle())
                .onTapGesture { p in
                    let x = Int(p.x/cell), y = Int(p.y/cell)
                    if x < side && y < side {toggle(labels[y*side+x])}
                }.position(x:g.size.width/2,y:g.size.height/2)
        }
    }
}

private struct ChildGateDialog:View {
    @ObservedObject var m:Workspace
    let frame:Frame,run:ClusterRun,f:PopulationFilter
    @State private var name:String
    @State private var singleTube:Bool
    @Environment(\.dismiss) private var dismiss
    private var options:AnalysisOptions {run.options}
    init(m:Workspace,frame:Frame,run:ClusterRun,f:PopulationFilter) {
        self.m = m; self.frame = frame; self.run = run; self.f = f
        _singleTube = State(initialValue:f.tube != nil)
        let base = String(f.groups.sorted().map(run.options.group).joined(separator:"+").prefix(44))
        var initial = base
        var number = 1
        while number < 999 && !m.validPopulationName(initial,indices:run.options.indices) {
            number += 1; initial = base+"-\(number)"
        }
        _name = State(initialValue:initial)
    }
    private var groupNames:String { f.groups.sorted().map(options.group).joined(separator:"+") }
    private var destination:[SummaryRow] {
        let names = m.project.groupNames
        return run.result.rows.filter { row in
            (!singleTube || f.tube == nil || row.index == f.tube) &&
                (f.sampleGroup == nil || names[row.index] == f.sampleGroup)
        }
    }
    private func gateSize(_ row:SummaryRow) -> Int {
        f.groups.reduce(0){$0 + (row.sizes?[$1] ?? 0)}
    }
    var body:some View {
        let clean = name.trimmingCharacters(in:.whitespacesAndNewlines)
        let valid = m.validPopulationName(clean,indices:destination.map(\.index))
        let count = destination.map(gateSize).reduce(0,+)
        return VStack(alignment:.leading,spacing:14) {
            Text(m.tr("Create a child gate","将所选群体创建为子门")).font(.title3.bold())
            Text(run.name + "   ·   " + groupNames).lineLimit(2).help(groupNames)
            Text(m.tr("Selected groups form one gate. Its members are fixed to the original events. Narrowing the parent hides excluded events.",
                      "所选群体合并为一个子门，可继续圈门或统计。成员按本次分群固定，父门缩小时只保留仍在父门内的事件。"))
                .supporting().fixedSize(horizontal:false,vertical:true)
            HStack {
                Text(m.tr("Parent","父门")).supporting()
                Text(m.gateLabel(options.parent)).lineLimit(1).help(m.gateLabel(options.parent))
                Image(systemName:"chevron.right").foregroundStyle(Theme.muted)
                TextField(m.tr("Child gate name","子门名称"),text:$name).textFieldStyle(.roundedBorder).frame(minWidth:190)
            }
            if m.population?.embedding != nil,let index = m.project.embeddingIndex {
                Label(m.tr("Opens in UMAP run \(index+1) · UMAP 1 × UMAP 2","创建后沿用原图坐标 · UMAP 第 \(index+1) 次"),systemImage:"point.3.connected.trianglepath.dotted")
                    .foregroundStyle(Theme.green).font(.system(size:12))
            }
            if let i = f.tube, options.indices.count > 1 {
                Picker(m.tr("Samples","样本"),selection:$singleTube) {
                    Text(m.tr("Only ","仅 ") + frame.samples[i].label).tag(true)
                    Text(m.tr("All \(options.indices.count) participating tubes","全部 \(options.indices.count) 管参与样本")).tag(false)
                }
            }
            HStack {
                Text(m.tr("\(destination.count) tubes","\(destination.count) 管样本")).sectionHeading()
                Spacer()
                Text(m.tr("\(count.formatted()) events","共 \(count.formatted()) 个事件")).fontWeight(.medium)
            }
            ScrollView {
                VStack(spacing:8) {
                    ForEach(destination,id:\.index) {row in
                        HStack {
                            Text(frame.samples[row.index].label).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text("\(gateSize(row).formatted()) / \(row.count.formatted())").monospacedDigit()
                            Text(fraction(gateSize(row),row.count)).frame(width:72,alignment:.trailing).foregroundStyle(Theme.green)
                        }
                    }
                }.padding(10)
            }.frame(height:min(140,CGFloat(destination.count)*25+20)).background(Theme.background,in:RoundedRectangle(cornerRadius:8))
            if !valid || count == 0 {
                Text(count == 0 ? m.tr("No events in the selected samples.","所选样本中没有命中事件。") :
                        m.tr("Enter a unique name of up to 48 characters.","请输入不重复的子门名，最多 48 个字符。"))
                    .foregroundStyle(.orange)
            }
            Divider()
            HStack {
                Button(m.tr("Cancel","取消")) {dismiss()}.keyboardShortcut(.cancelAction)
                Spacer()
                ForEach([true,false],id:\.self) { again in
                    Button(again ? m.tr("Create and recluster","创建并重新分群") : m.tr("Create and view","创建并查看")) {
                        dismiss()
                        m.savePopulation(clean,recluster:again,only:singleTube ? f.tube : nil)
                    }.buttonStyle(ActionStyle(primary:!again)).disabled(!valid || count == 0)
                }
            }
        }.padding(22).frame(width:485).background(Theme.surface)
    }
}
