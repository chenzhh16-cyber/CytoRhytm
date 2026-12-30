import SwiftUI

enum StatMetric {
    static let frequencies = ["count","pctParent","pctGrand","pctTotal"]
    static let overlap = ["intersection","pctReference","pctTarget"]
    static let intensity = ["median","mean","graphGeoMean","mode","sd","cv","robustSD","robustCV","mad","madPct",
                            "p25","p75","percentile","minimum","maximum"]
    static let all = frequencies + overlap + intensity
    static let defaults = ["count","pctParent","pctTotal","median","mean"]
    static func title(_ key: String, _ m: Workspace, _ percentile: Double? = nil) -> String {
        switch key {
        case "count": return m.tr("Count","事件数")
        case "pctParent": return m.tr("% Parent","占父门 %")
        case "pctGrand": return m.tr("% Grandparent","占祖父门 %")
        case "pctTotal": return m.tr("% Total","占全部 %")
        case "intersection": return m.tr("Intersection","交集事件数")
        case "pctReference": return m.tr("% of reference","占指定门 %")
        case "pctTarget": return m.tr("% of target","交集占目标 %")
        case "mean": return m.tr("Mean","算术均值")
        case "median": return m.tr("Median","中位数")
        case "graphGeoMean": return m.tr("GeoMean¹","几何均值¹")
        case "mode": return m.tr("Mode¹","众数¹")
        case "percentile": return percentile.map{String(format:"P%g",$0)} ?? m.tr("Percentile","百分位数")
        case "sd":return "SD"
        case "cv":return "CV %"
        case "robustSD":return "rSD"
        case "robustCV":return "rCV %"
        case "mad":return "MAD"
        case "madPct":return "MAD %"
        case "p25":return "P25"
        case "p75":return "P75"
        case "minimum":return "Min"
        case "maximum":return "Max"
        default:return key
        }
    }
}
extension AnalysisOptions {
    var statisticsColumns: [String] { methods ?? StatMetric.frequencies + StatMetric.intensity }
    var usesReference: Bool { statisticsColumns.contains(where:StatMetric.overlap.contains) }
    func statisticsTitle(_ m: Workspace) -> String {
        let title = allGates == true ? m.tr("All populations","全部群体") :
            (populations ?? [parent]).map(m.gateLabel).joined(separator:", ")
        return title
    }
    var displayColumns:[StatColumn] {
        statisticsColumns.flatMap { key in
            StatMetric.overlap.contains(key) ? references.indices.map{StatColumn(key:key,reference:$0)} : [StatColumn(key:key)]
        }
    }
}
struct StatColumn: Hashable {
    let key:String
    var reference:Int?
    func title(_ m:Workspace,_ opts:AnalysisOptions) -> String {
        guard let reference else {return StatMetric.title(key,m,opts.percentile)}
        let name = m.gateLabel(opts.references[reference])
        switch key {
        case "intersection": return m.tr("Overlap with \(name)","与 \(name) 交集数")
        case "pctReference": return m.tr("% of \(name)","占 \(name) %")
        default:return m.tr("\(name) in target %","目标中 \(name) %")
        }
    }
}

private struct Metrics {
    var methods = Set(StatMetric.defaults)
    var references = [String]()
    var percentile = "95"
    var includesTotal:Bool { references.contains("All") && methods.contains("pctReference") }
    var needsReference:Bool { !methods.isDisjoint(with:StatMetric.overlap) }
    var valid:Bool {
        !methods.isEmpty && (!needsReference || !references.isEmpty) &&
        (!methods.contains("percentile") || (0...100).contains(Double(percentile) ?? -1))
    }
}

struct StatisticsWorkbench: View {
    @ObservedObject var m: Workspace
    let frame: Frame
    @State private var tubes = Set<Int>()
    @State private var channels = Set<String>()
    @State private var gates = Set<String>()
    @State private var selection = Metrics()
    private var methods:Set<String> { selection.methods }
    private var references:[String] { selection.needsReference ? selection.references : [] }
    @State private var chooseMethods = false
    private var populations: [String] {
        var seen = Set<String>()
        return frame.samples.flatMap(\.stats).map(\.id).filter { seen.insert($0).inserted }
    }
    private var needsChannels: Bool { !methods.isDisjoint(with:StatMetric.intensity) }
    private var options: AnalysisOptions {
        let wanted = populations.filter(gates.contains)
        let all = wanted.count == populations.count
        return AnalysisOptions(kind:.statistics, indices:tubes.sorted(),
            features:needsChannels ? frame.channels.map(\.name).filter(channels.contains) : [],
            parent:all ? "All" : wanted.first ?? "All",
            percentile:methods.contains("percentile") ? Double(selection.percentile) : nil,
            allGates:all ? true : nil, populations:all ? nil : wanted,
            methods:StatMetric.all.filter(methods.contains), reference:references.first,
            additionalReferences:references.count > 1 ? Array(references.dropFirst()) : nil)
    }
    private var available: Set<String> { Set(tubes.flatMap { frame.samples[$0].stats.map(\.id) }) }
    private var canRun: Bool {
        selection.valid && !tubes.isEmpty && !gates.isEmpty && (!needsChannels || !channels.isEmpty) && !missing
    }
    private var missing: Bool {
        !Set(references).isSubset(of:available) || (gates.count != populations.count && !gates.isSubset(of:available))
    }
    private func toggle<T:Hashable>(_ value:T, _ selection:Binding<Set<T>>) -> Binding<Bool> {
        Binding(get:{ selection.wrappedValue.contains(value) },set:{ on in
            if on { selection.wrappedValue.insert(value) } else { selection.wrappedValue.remove(value) }
        })
    }
    private func selectionHeader<T:Hashable>(_ title:String, _ values:[T], _ selected:Binding<Set<T>>) -> some View {
        HStack {
            Text(title).sectionHeading()
            Text("\(selected.wrappedValue.count) / \(values.count)").supporting()
            Spacer()
            Button(m.tr("All","全选")) { selected.wrappedValue = Set(values) }.foregroundStyle(Theme.green)
            Button(m.tr("Clear","清空")) { selected.wrappedValue = [] }.foregroundStyle(Theme.muted)
        }.buttonStyle(.plain)
    }
    private var setup: some View {
        VStack(alignment:.leading,spacing:12) {
            Button { chooseMethods = true } label: {
                HStack {
                    Image(systemName:"slider.horizontal.3")
                    Text(m.tr("Choose statistics","选择统计项目"))
                    Spacer()
                    Text("\(options.displayColumns.count)").monospacedDigit()
                    Image(systemName:"chevron.right").font(.caption)
                }.padding(.horizontal,9)
            }.buttonStyle(ActionStyle()).sheet(isPresented:$chooseMethods) {
                StatisticsDialog(m:m,populations:populations + references.filter{!populations.contains($0)},
                    available:available,targets:populations.filter(gates.contains),draft:selection) {selection = $0}
            }
            let labels = options.displayColumns.map{$0.title(m,options)}.joined(separator:"  ·  ")
            Text(labels).lineLimit(3).supporting().help(labels)
            Divider()
            ScrollView {
                LazyVStack(alignment:.leading,spacing:11) {
                    selectionHeader(m.tr("Target populations","目标群体"),populations,$gates)
                    ForEach(populations,id:\.self) { id in
                        Toggle(m.gateLabel(id),isOn:toggle(id,$gates)).lineLimit(1).help(m.gateLabel(id))
                    }
                    Divider()
                    selectionHeader(m.tr("Samples","样本"),Array(frame.samples.indices),$tubes)
                    GroupSelectionMenu(m:m,eligible:Set(frame.samples.indices),selection:$tubes)
                    if let groups = m.project.wspGroups, !groups.isEmpty {
                        Menu(m.tr("Select WSP group","按 WSP 分组选管")) {
                            ForEach(groups.keys.sorted(),id:\.self) { key in
                                Button(key) {
                                    let members = Set(groups[key] ?? [])
                                    tubes = Set(frame.samples.indices.filter{members.contains(frame.samples[$0].sha)})
                                }
                            }
                        }.menuStyle(.borderlessButton)
                    }
                    ForEach(frame.samples.indices,id:\.self) { i in
                        Toggle(frame.samples[i].label,isOn:toggle(i,$tubes)).lineLimit(1).truncationMode(.middle).help(frame.samples[i].file)
                    }
                    if needsChannels {
                        Divider()
                        selectionHeader(m.tr("Channels","通道"),frame.channels.map(\.name),$channels)
                        Button(m.tr("Select signals","只选信号通道")) { selectSignals() }.buttonStyle(.plain).foregroundStyle(Theme.green)
                        ForEach(frame.channels) { ch in
                            Toggle(ch.label,isOn:toggle(ch.name,$channels)).lineLimit(1).truncationMode(.middle).help(ch.label)
                        }
                    }
                }.toggleStyle(.checkbox).padding(.horizontal,2)
            }
            if missing {
                Text(m.tr("Some gates are absent from all selected tubes.","所选样本中找不到部分门。")).font(.caption).foregroundStyle(.orange)
            }
            Button { m.analyze(options) } label: {
                Text(m.project.currentTable?.result == nil ? m.tr("Run analysis","运行统计") : m.tr("Run into a new table","计算并新建统计表")).frame(maxWidth:.infinity)
            }.buttonStyle(ActionStyle(primary:true)).disabled(!canRun).keyboardShortcut(.return,modifiers:.command)
        }.padding(18).tint(Theme.green).workbenchRail()
    }
    private func selectSignals() { channels = Set(frame.channels.filter{$0.role == "signal"}.map(\.name)) }
    var body: some View {
        VStack(spacing:0) {
            HStack {
                Picker("",selection:$m.comparingGroups) {
                    Text(m.tr("Statistics tables","统计表")).tag(false)
                    Text(m.tr("Group comparison","组间比较")).tag(true)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                Spacer()
                if m.comparingGroups { ComparisonTablePicker(m:m) }
            }.padding(.horizontal,18).frame(height:44).background(Theme.surface)
            Divider()
            if m.comparingGroups {
                GroupComparisonView(m:m,frame:frame)
            } else {
                tablePane
            }
        }.onAppear { restore() }
        .onChange(of:frame.hasPendingSamples) { _,pending in if !pending { restore() } }
        .onChange(of:m.project.currentTable?.id) { _,_ in restore() }
    }
    private var tablePane: some View {
        HStack(spacing:0) {
            setup.disabled(frame.hasPendingSamples)
            VStack(spacing:0) {
                TablesBar(m:m,options:options,canCreate:canRun && !frame.hasPendingSamples)
                Divider()
                ReportView(m:m,settings:options)
            }.canvasPane()
        }
    }
    private func restore() {
        tubes = Set(frame.samples.indices)
        gates = [m.project.focus]
        selectSignals()
        selection = Metrics()
        if let saved = m.project.currentTable?.options {
            tubes = Set(saved.indices)
            if !saved.features.isEmpty { channels = Set(saved.features) }
            gates = Set(saved.allGates == true ? populations : saved.populations ?? [saved.parent]).intersection(populations)
            selection = Metrics(methods:Set(saved.statisticsColumns),references:saved.references,
                                percentile:String(format:"%g",saved.percentile ?? 95))
        }
    }
}

private struct StatisticsDialog: View {
    @ObservedObject var m: Workspace
    let populations:[String], available:Set<String>, targets:[String]
    @State var draft:Metrics
    let apply:(Metrics)->Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    private var choices:[String] {
        populations.filter { query.isEmpty || m.gateLabel($0).localizedCaseInsensitiveContains(query) }
    }
    private func toggle(_ key:String) -> some View {
        Toggle(StatMetric.title(key,m),isOn:Binding(get:{draft.methods.contains(key)},set:{on in
            if on {draft.methods.insert(key)} else {draft.methods.remove(key)}
        })).disabled(key == "pctTotal" && draft.includesTotal)
    }
    private var summary:some View {
        VStack(alignment:.leading,spacing:12) {
            Text(m.tr("Counts and frequencies","事件数与常用占比")).sectionHeading()
            LazyVGrid(columns:Array(repeating:GridItem(.flexible(),alignment:.leading),count:2),spacing:10) {
                ForEach(StatMetric.frequencies,id:\.self) { toggle($0) }
            }
            Text(m.tr("Parent and grandparent follow each target’s gate path.","父门和祖父门按每个目标群体的路径自动确定。")).supporting()
            Divider()
            Text(m.tr("Channel intensity and spread","通道强度与分布")).sectionHeading()
            LazyVGrid(columns:Array(repeating:GridItem(.flexible(),alignment:.leading),count:3),spacing:12) {
                ForEach(StatMetric.intensity,id:\.self) { toggle($0) }
            }
            if draft.methods.contains("percentile") {
                HStack {
                    Text(m.tr("Percentile","百分位数"))
                    TextField("95",text:$draft.percentile).frame(width:55)
                    Text("0 – 100").supporting()
                }
            }
            Text(m.tr("¹ Computed in 1,024 bins on the channel scale.","¹ 按通道标度分为 1,024 个区间计算。")).supporting()
            Spacer(minLength:0)
        }.frame(width:342,alignment:.leading)
    }
    private func reference(_ id:String) -> some View {
        let selected = draft.references.contains(id)
        return Toggle(isOn:Binding(get:{selected},set:{on in
            if on {
                if !draft.needsReference {draft.methods.insert("pctReference")}
                draft.references.append(id)
            } else {
                draft.references.removeAll{$0 == id}
                if draft.references.isEmpty {draft.methods.subtract(StatMetric.overlap)}
            }
        })) {
            HStack {
                Text(m.gateLabel(id)).lineLimit(1).truncationMode(.middle)
                Spacer()
                if !available.contains(id) { Text(m.tr("Unavailable","无此门")).foregroundStyle(.orange) }
                else if selected && draft.methods.contains("pctReference") {
                    Text(m.tr("% of \(m.gateLabel(id))","占 \(m.gateLabel(id)) %")).lineLimit(1).foregroundStyle(Theme.green)
                }
            }
        }.disabled(!selected && !available.contains(id)).help(m.gateLabel(id))
    }
    private var denominators:some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Text(m.tr("Choose denominators","自选分母门")).sectionHeading()
                Text(m.tr("Optional · multiple","可选 · 可多选")).supporting()
                Spacer()
                Button(m.tr("Clear","清空")) { draft.references = []; draft.methods.subtract(StatMetric.overlap) }
                    .buttonStyle(.plain).foregroundStyle(Theme.green)
            }
            Text(m.tr("For each gate, divide its overlap with the target by that gate’s event count.","每选一个门，增加一列占比。分子为目标与该门的交集数，分母为该门事件数。"))
                .supporting().fixedSize(horizontal:false,vertical:true)
            SearchField(placeholder:m.tr("Find gate","搜索门名"),text:$query)
            ScrollView {
                LazyVStack(alignment:.leading,spacing:10) {
                    ForEach(choices,id:\.self) { reference($0) }
                }.padding(9)
            }.background(Theme.background,in:RoundedRectangle(cornerRadius:8))
            HStack(spacing:14) {toggle("pctReference"); toggle("intersection") }
            toggle("pctTarget").help(m.tr("Intersection divided by the target count","交集数除以目标群体事件数"))
            if draft.needsReference && draft.references.isEmpty {
                Text(m.tr("Choose at least one gate above.","请在上方选择分母门。")).foregroundStyle(.orange)
            }
        }.frame(width:310)
    }
    var body:some View {
        VStack(alignment:.leading,spacing:15) {
            HStack {
                Text(m.tr("Choose statistics","选择统计项目")).font(.title3.bold())
                Spacer()
                Text(m.tr("Target · ","目标群体 · ") + targets.map(m.gateLabel).joined(separator:", ")).supporting().lineLimit(1)
            }
            Divider()
            HStack(alignment:.top,spacing:21) { summary; Divider(); denominators }.frame(height:370)
            Divider()
            HStack {
                Button(m.tr("Defaults","恢复常用项")) {draft = Metrics()}
                Button(m.tr("Select all","全选")) {draft.methods = Set(StatMetric.all)}
                Button(m.tr("Clear all","全部清空")) {draft = Metrics(methods:[])}
                Spacer()
                Button(m.tr("Cancel","取消")) {dismiss()}.keyboardShortcut(.cancelAction)
                Button(m.tr("Apply","应用")) {apply(draft); dismiss()}.keyboardShortcut(.defaultAction)
                    .disabled(!draft.valid || (draft.needsReference && !Set(draft.references).isSubset(of:available)))
            }
        }.onChange(of:draft.includesTotal && draft.methods.contains("pctTotal"),initial:true) { _,duplicate in
            if duplicate {draft.methods.remove("pctTotal")}
        }.padding(22).toggleStyle(.checkbox).tint(Theme.green).background(Theme.surface)
    }
}
