import SwiftUI

struct ComparisonTablePicker:View {
    @ObservedObject var m:Workspace
    var body:some View {
        let tables = (m.project.tables ?? []).filter{$0.result != nil && $0.waiting != true}
        if !tables.isEmpty {
            Picker(m.tr("Saved table","已保存的表"),selection:Binding(get:{
                tables.first(where:{$0.id == m.project.currentTable?.id})?.id ?? tables[0].id
            },set:m.selectTable)) {
                ForEach(tables) { Text($0.name).tag($0.id) }
            }.frame(maxWidth:320).disabled(m.busy != nil)
        }
    }
}

struct GroupComparisonView:View {
    @ObservedObject var m:Workspace
    let frame:Frame
    var body:some View {
        let tables = (m.project.tables ?? []).filter{$0.result != nil && $0.waiting != true}
        if let table = tables.first(where:{$0.id == m.project.currentTable?.id}) ?? tables.first,
           let source = ComparisonSource(table) {
            ComparisonPanel(m:m,frame:frame,source:source,data:ComparisonData(source,m.project))
                .id(table.id)
        } else {
            ContentUnavailableView(m.tr("No saved statistics","暂无已保存的统计结果"),
                systemImage:"tablecells",description:Text(m.tr("Run a statistics table containing the groups you want to compare.",
                                                                "请在「统计表」中选择要比较的各组样本，运行一次统计。"))).canvasPane()
        }
    }
}

private struct ComparisonPanel:View {
    @ObservedObject var m:Workspace
    let frame:Frame
    let source:ComparisonSource
    let data:ComparisonData
    @State private var editIDs = false
    @State private var editGroups = false
    private var settings:GroupComparisonSettings {source.settings}
    private func change(_ edit:(inout GroupComparisonSettings)->Void) {
        var next = settings
        edit(&next)
        m.setComparison(next,table:source.table.id)
    }
    private func flag(_ key:WritableKeyPath<GroupComparisonSettings,Bool>) -> Binding<Bool> {
        Binding(get:{settings[keyPath:key]},set:{v in change{$0[keyPath:key] = v}})
    }
    private var title:String {
        var labels = [m.gateLabel(source.gate),source.column.title(m,source.table.options)]
        if let channel = source.channel {labels.append(m.label(channel))}
        return labels.joined(separator:"  ·  ")
    }
    private var measurement:some View {
        VStack(alignment:.leading,spacing:9) {
            Text(m.tr("Measurement","比较指标")).sectionHeading()
            Picker(m.tr("Population","群体"),selection:Binding(get:{source.gate},set:{v in change{$0.gate = v}})) {
                ForEach(source.gates,id:\.self) { Text(m.gateLabel($0)).tag($0) }
            }
            Picker(m.tr("Statistic","统计项"),selection:Binding(get:{source.column},set:{v in
                change{$0.method = v.key; $0.reference = v.reference}
            })) {
                ForEach(source.columns,id:\.self) { c in Text(c.title(m,source.table.options)).tag(c) }
            }
            if let channel = source.channel {
                Picker(m.tr("Channel","通道"),selection:Binding(get:{channel},set:{v in change{$0.channel = v}})) {
                    ForEach(source.table.options.features,id:\.self) {Text(m.label($0)).tag($0)}
                }
            }
        }
    }
    private var groupList:some View {
        let palette = m.project.groupPalette
        let counts = Dictionary(grouping:data.rows,by:\.group)
        return VStack(alignment:.leading,spacing:9) {
            HStack {
                Text(m.tr("Groups","样本分组")).sectionHeading()
                Spacer()
                Button(m.tr("Edit groups","编辑分组")) {editGroups = true}.buttonStyle(.plain).foregroundStyle(Theme.green)
            }
            ForEach(data.groups,id:\.self) { name in
                Toggle(isOn:Binding(get:{!settings.excluded.contains(name)},set:{v in
                    change{if v {$0.excluded.remove(name)} else {$0.excluded.insert(name)}}
                })) {
                    HStack {
                        Circle().fill(Color(plotRGB:palette[name] ?? 0x008874)).frame(width:9,height:9)
                        Text(name).lineLimit(1).help(name)
                        Spacer()
                        let n = counts[name]?.count ?? 0
                        Text(m.tr(n == 1 ? "1 tube" : "\(n) tubes","\(n) 管")).supporting()
                    }
                }.toggleStyle(.checkbox)
            }
            if let n = counts[""]?.count {
                Text(m.tr("Ungrouped · \(n) excluded","未分组 · 排除 \(n) 管")).supporting()
            }
        }
    }
    private var rail:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:14) {
                measurement
                Divider()
                groupList
                Divider()
                Text(m.tr("Biological replicates","生物学重复")).sectionHeading()
                Button {editIDs = true} label: {
                    Label(m.tr("Edit IDs & inspect tubes","编辑 ID 与核对样本"),systemImage:"list.bullet.rectangle")
                        .frame(maxWidth:.infinity)
                }.buttonStyle(ActionStyle())
                Text(m.tr("Within a group, tubes sharing an ID are averaged. Blank IDs are excluded.",
                          "同组同 ID 的技术重复先取均值。空 ID 不计入 n。")).supporting()
                Picker("",selection:flag(\.paired)) {
                    Text(m.tr("Independent","非配对")).tag(false)
                    Text(m.tr("Paired","配对")).tag(true)
                }.labelsHidden().pickerStyle(.segmented)
                if settings.paired {
                    Text(m.tr("Match by ID across all selected groups. Use complete sets only.",
                              "按 ID 跨组匹配，仅纳入所有选中组都有有效值的重复。")).supporting()
                }
                Divider()
                Text(m.tr("Inference","统计检验")).sectionHeading()
                Picker("",selection:flag(\.rank)) {
                    Text(m.tr("Parametric","参数")).tag(false)
                    Text(m.tr("Rank-based","非参数")).tag(true)
                }.labelsHidden().pickerStyle(.segmented)
                Text(data.assumptions(m)).supporting().fixedSize(horizontal:false,vertical:true)
            }.padding(18)
        }.workbenchRail().disabled(m.busy != nil || m.importing)
    }
    var body:some View {
        HStack(spacing:0) {
            rail
            VStack(spacing:0) {
                HStack {
                    Text(title).sectionHeading().lineLimit(1).help(title)
                    Spacer()
                    Button(m.tr("Tube details","逐管明细")) {editIDs = true}.buttonStyle(ActionStyle(plain:true))
                }.padding(.horizontal,18).frame(height:46)
                Divider()
                if data.selected.count < 2 {
                    prompt(m.tr("Choose at least two groups","请至少选择两组"),
                           m.tr("Only samples in this saved table are available.","仅比较该统计表中已有的样本。"),
                           m.tr("Edit groups","编辑分组")) {editGroups = true}
                } else if !data.conflict.isEmpty {
                    let names = data.conflict.sorted().prefix(6).joined(separator:", ")
                    prompt(m.tr("IDs shared across independent groups","非配对组之间存在重复 ID"),
                           m.tr("Check \(names) or switch to paired analysis.","请核对 \(names)，或切换到配对分析。"),
                           m.tr("Review IDs","核对 ID")) {editIDs = true}
                } else if !data.usable {
                    prompt(m.tr("No eligible replicates","暂无有效生物学重复"),
                           m.tr("Check IDs, missing values and matching across groups.","请检查 ID、缺失值和各组的配对情况。"),
                           m.tr("Edit biological IDs","编辑生物学重复 ID")) {editIDs = true}
                } else {
                    ComparisonOutput(m:m,data:data,title:title,table:source.table.name,
                        plot:Binding(get:{settings.plot},set:{v in change{$0.plot = v}}))
                }
            }.canvasPane()
        }.tint(Theme.green)
        .sheet(isPresented:$editIDs) { ComparisonIDEditor(m:m,data:data) }
        .sheet(isPresented:$editGroups) {
            VStack(spacing:0) {
                SampleGroupEditor(m:m,frame:frame,standalone:true)
                Divider()
                Button(m.tr("Done","完成")) {editGroups = false}.keyboardShortcut(.defaultAction).padding(12)
            }.frame(width:900,height:530)
        }
    }
    private func prompt(_ heading:String,_ message:String,_ button:String,action:@escaping ()->Void) -> some View {
        VStack(spacing:15) {
            Image(systemName:"chart.dots.scatter").font(.largeTitle).foregroundStyle(Theme.green)
            Text(heading).font(.title3.bold())
            Text(message).supporting().multilineTextAlignment(.center).frame(maxWidth:390)
            Button(button,action:action).buttonStyle(ActionStyle(primary:true))
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
    }
}

private struct ComparisonIDEditor:View {
    @ObservedObject var m:Workspace
    let data:ComparisonData
    @Environment(\.dismiss) var dismiss
    @State private var edits = [String:String]()
    @State private var problem = false
    private func paste() {
        var raw = NSPasteboard.general.string(forType:.string) ?? ""
        if raw.last?.isNewline == true {raw.removeLast()}
        let ids = raw.split(omittingEmptySubsequences:false,whereSeparator:\.isNewline).map(String.init)
        problem = ids.count != data.rows.count || ids.contains{$0.contains("\t")}
        if !problem { for (tube,value) in zip(data.rows,ids) { edits[tube.sha] = value } }
    }
    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            Text(m.tr("Biological replicate IDs","生物学重复 ID")).font(.title3.bold())
            Text(m.tr("IDs apply across project tables. Use one ID per subject. Reuse it for technical repeats and matched conditions.",
                      "ID 在项目内各表通用。每个生物个体使用一个 ID，技术重复和配对条件沿用相同 ID。")).supporting()
            HStack {
                Button(m.tr("Paste one column","粘贴一列 ID"),action:paste)
                Button(m.tr("Each blank is independent","空白项按独立样本编号")) {
                    var used = Set((m.project.biologicalIDs ?? [:]).values.map{$0.lowercased()})
                    used.formUnion(edits.values.map{$0.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()})
                    for row in data.rows where (edits[row.sha] ?? row.subject).isEmpty {
                        var candidate = "S\(row.id + 1)"
                        while used.contains(candidate.lowercased()) {candidate += "_"}
                        used.insert(candidate.lowercased())
                        edits[row.sha] = candidate
                    }
                }.help(m.tr("Use only if each tube is an independent biological replicate.",
                            "仅当每管均为独立生物学重复时使用。"))
                if problem {Text(m.tr("Paste \(data.rows.count) rows in order.","请按顺序粘贴 \(data.rows.count) 行。")).foregroundStyle(.orange)}
            }
            HStack {
                Text(m.tr("Sample","样本")).frame(width:225,alignment:.leading)
                Text(m.tr("Group","组别")).frame(width:115,alignment:.leading)
                Text(m.tr("Biological ID","生物学 ID")).frame(width:145,alignment:.leading)
                Text(m.tr("Value","数值")).frame(width:88,alignment:.trailing)
                Text(m.tr("Saved status","当前状态"))
            }.supporting()
            Divider()
            ScrollView {
                LazyVStack(alignment:.leading,spacing:9) {
                    ForEach(data.rows) { row in
                        HStack {
                            Text(row.file).lineLimit(1).truncationMode(.middle).frame(width:225,alignment:.leading).help(row.file)
                            Text(m.groupLabel(row.group)).lineLimit(1).frame(width:115,alignment:.leading).help(row.group)
                            TextField("ID",text:Binding(get:{edits[row.sha] ?? row.subject},set:{edits[row.sha] = $0}))
                                .frame(width:145)
                            Text(comparisonNumber(row.value)).monospacedDigit().frame(width:88,alignment:.trailing)
                            Text(data.status(row,m)).supporting()
                        }
                    }
                }.padding(.vertical,4)
            }
            Divider()
            HStack {
                Text(m.tr("Status reflects the last applied IDs.","状态基于已应用的 ID。")).supporting()
                Spacer()
                Button(m.tr("Cancel","取消")) {dismiss()}.keyboardShortcut(.cancelAction)
                Button(m.tr("Apply","应用")) {m.setBiologicalIDs(edits); dismiss()}
                    .keyboardShortcut(.defaultAction).disabled(m.busy != nil || m.importing)
            }
        }.padding(20).frame(width:810,height:520)
    }
}
