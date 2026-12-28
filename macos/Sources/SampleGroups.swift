import SwiftUI

extension Workspace {
    func groupLabel(_ name:String) -> String {name.isEmpty ? tr("Ungrouped","未分组") : name}
}

struct GroupSelectionMenu:View {
    @ObservedObject var m:Workspace
    let eligible:Set<Int>
    @Binding var selection:Set<Int>
    var body:some View {
        let names = m.project.groupNames
        let members = Dictionary(grouping:eligible.filter{names.indices.contains($0)},by:{names[$0]})
        if members.keys.contains(where:{!$0.isEmpty}) {
            Menu(m.tr("By group","按组选择")) {
                ForEach(members.keys.sorted(),id:\.self) {name in
                    let tubes = Set(members[name] ?? [])
                    Toggle(m.groupLabel(name)+" (\(tubes.count))",isOn:Binding(get:{
                        tubes.isSubset(of:selection)
                    },set:{checked in
                        if checked {selection.formUnion(tubes)} else {selection.subtract(tubes)}
                    }))
                }
            }.fixedSize().help(m.tr("Check or uncheck all eligible tubes in a group","勾选或取消组内所有可用样本"))
        }
    }
}

struct SampleGroupEditor:View {
    @ObservedObject var m:Workspace
    let frame:Frame
    let standalone:Bool
    @State private var chosen = Set<Int>()
    @State private var name = ""
    @State private var search = ""
    @State private var scope:String?
    private struct Row:Identifiable {
        let id:Int
        let sample:Sample
        let group:String
        let color:UInt32
    }
    private var names:[String] {m.project.groupNames}
    private var groups:[String] {Set(names).subtracting([""]).sorted()}
    private var visible:[Row] {
        let labels = names, colors = LinkedMap.groupColors(labels)
        return frame.samples.indices.compactMap { i in
            guard labels.indices.contains(i), frame.samples[i].sha == m.project.fingerprints[i] else {return nil}
            let sample = frame.samples[i], group = labels[i]
            guard scope == nil || scope == group,
                  search.isEmpty || sample.label.localizedCaseInsensitiveContains(search) else {return nil}
            return Row(id:i,sample:sample,group:group,color:colors[group]!)
        }
    }
    private func apply(_ value:String) {
        m.assignSampleGroup(value,to:chosen)
        chosen.removeAll()
        name = ""
        if let scope, scope != value { self.scope = nil }
    }
    private func filter(_ group:String?,_ count:Int,_ color:UInt32? = nil) -> some View {
        Button {
            scope = group
            chosen.removeAll()
        } label: {
            HStack(spacing:10) {
                if let color {Circle().fill(Color(plotRGB:color)).frame(width:10,height:10)}
                else {Image(systemName:"testtube.2").foregroundStyle(Theme.green)}
                Text(group.map(m.groupLabel) ?? m.tr("All samples","全部样本")).lineLimit(1)
                Spacer()
                Text(count.formatted()).supporting().monospacedDigit()
            }.padding(.horizontal,11).frame(height:36)
                .background(scope == group ? Theme.pale : .clear,in:RoundedRectangle(cornerRadius:7))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
    private var sidebar:some View {
        let colors = LinkedMap.groupColors(names)
        let counts = Dictionary(grouping:names,by:{$0}).mapValues(\.count)
        return VStack(alignment:.leading,spacing:12) {
            HStack {
                Text(m.tr("Sample groups","样本分组")).sectionHeading()
                Spacer()
                Button(action:m.importPanel) {Image(systemName:"plus").barIcon()}
                    .help(m.tr("Import FCS","导入 FCS")).buttonStyle(.plain).disabled(m.importing)
            }.padding(.leading,10)
            ScrollView {
                LazyVStack(spacing:3) {
                    filter(nil,names.count)
                    filter("",counts[""] ?? 0,colors[""])
                    Divider().padding(.vertical,8)
                    ForEach(groups,id:\.self) { group in filter(group,counts[group] ?? 0,colors[group]) }
                }
            }
            if let wsp = m.project.wspGroups, !wsp.isEmpty {
                Menu(m.tr("Select FlowJo group","选择 FlowJo 组")) {
                    ForEach(wsp.keys.sorted(),id:\.self) { group in
                        Button(group) {
                            scope = nil; search = ""; name = group
                            let members = Set(wsp[group] ?? [])
                            chosen = Set(frame.samples.indices.filter{members.contains(frame.samples[$0].sha)})
                        }
                    }
                }
            }
            Text(m.tr("Groups are shared across this project, including UMAP and populations.",
                      "分组对整个项目生效，可用于 UMAP 和分群探索。")).supporting().fixedSize(horizontal:false,vertical:true).padding(9)
        }.padding(14).workbenchRail()
    }
    private var actions:some View {
        HStack(spacing:12) {
            Text(m.tr("\(chosen.count) selected","已选 \(chosen.count) 管")).monospacedDigit().fixedSize()
            TextField(m.tr("New group name","输入新组名"),text:$name)
                .textFieldStyle(.roundedBorder).onSubmit { if canAssign {apply(name)} }
            Button(m.tr("Assign","分组")) {apply(name)}.buttonStyle(ActionStyle(primary:true)).disabled(!canAssign)
            Menu(m.tr("Move to group","移到已有组")) {
                ForEach(groups,id:\.self) { group in Button(group){apply(group)} }
            }.fixedSize().disabled(chosen.isEmpty || groups.isEmpty)
            Button(m.tr("Ungroup","移出分组")) {apply("")}.buttonStyle(ActionStyle())
                .disabled(chosen.isEmpty)
        }.padding(.horizontal,20).frame(height:62).disabled(m.importing)
    }
    private var canAssign:Bool {
        !chosen.isEmpty && !name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
    }
    private func gate(_ i:Int) {
        m.navigate(.gating)
        m.choose(sample:i)
        m.showMain?()
    }
    private func table(_ rows:[Row]) -> some View {
        Table(rows,selection:$chosen) {
            TableColumn(m.tr("Sample","样本")) { row in
                Text(row.sample.label).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(row.sample.file)
            }
            TableColumn(m.tr("Group","分组")) { row in
                HStack(spacing:7) {
                    Circle().fill(Color(plotRGB:row.color)).frame(width:9,height:9)
                    Text(m.groupLabel(row.group)).lineLimit(1)
                }
            }.width(min:100,ideal:160)
            TableColumn(m.tr("Acquired","采集事件")) { row in
                Text((row.sample.acquired ?? row.sample.stats[0].count).formatted()).monospacedDigit()
            }.width(108)
            TableColumn(m.tr("Gating","门控")) { row in
                if row.sample.pending == true {Text(m.tr("Updating…","更新中…")).supporting()}
                else {Text(m.project.strategy(row.id) == nil ? m.tr("Shared","共用门") : m.tr("Independent","独立门"))}
            }.width(94)
        }.tableStyle(.inset(alternatesRowBackgrounds:true))
            .environment(\.defaultMinListRowHeight,34)
            .contextMenu(forSelectionType:Int.self) { selection in
                if selection.count == 1, let i = selection.first {
                    Button(m.tr("Open in Gating","进入圈门")) {gate(i)}
                }
            } primaryAction: { selection in
                if selection.count == 1, let i = selection.first {gate(i)}
            }
    }
    var body:some View {
        let rows = visible
        HStack(spacing:0) {
            sidebar
            VStack(spacing:0) {
                HStack(spacing:14) {
                    Text(scope.map(m.groupLabel) ?? m.tr("All samples","全部样本")).sectionHeading().lineLimit(1)
                    Text(rows.count.formatted()).supporting()
                    Spacer()
                    SearchField(placeholder:m.tr("Find sample","搜索样本"),text:$search).frame(maxWidth:215)
                    Button(m.tr("Select shown","全选可见")) {chosen = Set(rows.map(\.id))}
                    Button(m.tr("Deselect","取消选择")) {chosen.removeAll()}.disabled(chosen.isEmpty)
                    if !standalone {
                        Button {m.popBoard()} label:{Image(systemName:"macwindow.on.rectangle")}
                            .help(m.tr("Open in a new window","在新窗口打开"))
                    }
                }.buttonStyle(.plain).foregroundStyle(Theme.green).padding(.horizontal,20).frame(height:Theme.bar)
                Divider()
                table(rows)
                    .onChange(of:rows.map(\.id)) { _,ids in chosen.formIntersection(ids) }
                    .overlay { if rows.isEmpty {Text(m.tr("No matching samples","没有符合条件的样本")).supporting()} }
                Text(m.tr("⌘ click to select multiple samples · Shift click for a range · Double-click to gate",
                          "⌘ 点选多个样本  ·  Shift 连选  ·  双击进入圈门")).supporting()
                    .frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,20).padding(.vertical,9)
                Divider()
                actions
            }.canvasPane()
        }
    }
}
