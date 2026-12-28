import SwiftUI
import UniformTypeIdentifiers

struct SampleDrag:Codable,Transferable {
    let fingerprint:String
    static var transferRepresentation:some TransferRepresentation {
        CodableRepresentation(contentType:UTType(exportedAs:"org.cytorhytm.sample"))
            .visibility(.ownProcess)
    }
}

extension Workspace {
    func moveSamples(_ items:[SampleDrag],to group:String) -> Bool {
        guard !importing, busy == nil, !items.isEmpty, project.groupPalette[group] != nil else {return false}
        let keys = Set(items.map(\.fingerprint))
        let ids = Set(project.fingerprints.indices.filter{keys.contains(project.fingerprints[$0])})
        guard ids.count == keys.count else {return false}
        assignSampleGroup(group,to:ids)
        return true
    }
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
    @State private var targeted:String?
    @State private var creating = false
    @State private var draft = ""
    @State private var draftColor = Color.clear
    @FocusState private var editingName:Bool
    @AppStorage("workspaceSampleSort") private var field: SampleTableSort.Field = .name
    @AppStorage("workspaceSampleDescending") private var descending = false
    private var sort: SampleTableSort {
        SampleTableSort(field:field,order:descending ? .reverse : .forward)
    }
    private var columnOrder: Binding<[SampleTableSort]> {
        Binding(get:{
            field == .imported || field == .well ? [] : [sort]
        },set:{ descriptors in
            guard let first = descriptors.first else {return}
            field = first.field
            descending = first.order == .reverse
        })
    }
    private func title(_ key:SampleTableSort.Field) -> String {
        switch key {
        case .name: return m.tr("Sample","样本")
        case .group: return m.tr("Group","分组")
        case .acquired: return m.tr("Acquired","采集事件")
        case .gating: return m.tr("Gating","门控")
        case .well: return m.tr("Plate well","孔位")
        case .imported: return m.tr("Import order","导入顺序")
        }
    }
    private var sortMenu:some View {
        Menu {
            Picker(m.tr("Sort by","排序方式"),selection:Binding(get:{field},set:{key in
                field = key
                descending = false
            })) {
                ForEach(SampleTableSort.Field.allCases,id:\.self) { key in
                    Text(title(key)).tag(key)
                }
            }.pickerStyle(.inline)
            Divider()
            Picker(m.tr("Direction","顺序"),selection:$descending) {
                Text(m.tr("Ascending","升序")).tag(false)
                Text(m.tr("Descending","降序")).tag(true)
            }.pickerStyle(.inline)
        } label: {
            HStack(spacing:5) {
                Image(systemName:descending ? "arrow.down" : "arrow.up")
                Text(title(field)).lineLimit(1)
                Image(systemName:"chevron.down").font(.system(size:10,weight:.medium))
            }
        }.quietMenu().fixedSize()
            .accessibilityLabel(m.tr("Sort samples","样本排序"))
            .help(m.tr("Sort samples · Click a column heading to reverse the order","样本排序 · 再点列标题可反转顺序"))
    }
    private var names:[String] {m.project.groupNames}
    private var groups:[String] {m.project.groupPalette.keys.filter{!$0.isEmpty}.sorted{$0.localizedStandardCompare($1) == .orderedAscending}}
    private var visible:[SampleTableRow] {
        let labels = names, colors = m.project.groupPalette
        let rows = frame.samples.indices.compactMap { i -> SampleTableRow? in
            guard labels.indices.contains(i), frame.samples[i].sha == m.project.fingerprints[i] else {return nil}
            let sample = frame.samples[i], group = labels[i]
            guard scope == nil || scope == group,
                  search.isEmpty || sample.label.localizedCaseInsensitiveContains(search) else {return nil}
            return SampleTableRow(id:i,sample:sample,group:group,color:colors[group]!,
                                  independent:m.project.strategy(i) != nil,readWell:field == .well)
        }
        return rows.sorted(using:sort)
    }
    private func apply(_ value:String) {
        m.assignSampleGroup(value,to:chosen)
        chosen.removeAll()
        name = ""
        if let scope, scope != value { self.scope = nil }
    }
    private var newGroup:some View {
        let key = draft.trimmingCharacters(in:.whitespacesAndNewlines)
        let duplicate = groups.contains(key)
        return VStack(alignment:.leading,spacing:12) {
            Text(m.tr("New group","新建分组")).sectionHeading()
            HStack {
                ColorPicker(m.tr("Group color","分组颜色"),selection:$draftColor,supportsOpacity:false).labelsHidden()
                TextField(m.tr("Group name","分组名称"),text:$draft).focused($editingName)
            }
            if duplicate {Text(m.tr("This group already exists.","分组已存在。")).supporting()}
            HStack {
                Spacer()
                Button(m.tr("Cancel","取消")) {creating = false}.keyboardShortcut(.cancelAction)
                Button(m.tr("Create","创建")) {
                    m.setGroupColor(draftColor.plotRGB,for:key)
                    creating = false
                }.keyboardShortcut(.defaultAction).disabled(duplicate || key.isEmpty || m.importing || m.busy != nil)
            }
        }.padding(16).frame(width:260).onAppear {editingName = true}
    }
    private func filter(_ group:String?,_ count:Int,_ color:UInt32? = nil) -> some View {
        let title = group.map(m.groupLabel) ?? m.tr("All samples","全部样本")
        let row = HStack(spacing:8) {
            if let group, !group.isEmpty, let color {
                ColorPicker(title,selection:Binding(get:{Color(plotRGB:color)},set:{
                    m.setGroupColor($0.plotRGB,for:group)
                }),supportsOpacity:false).labelsHidden().controlSize(.small)
                    .help(m.tr("Change group color","更改分组颜色")).disabled(m.importing || m.busy != nil)
            }
            Button {
                scope = group
                chosen.removeAll()
            } label: {
                HStack(spacing:10) {
                    if group == nil {Image(systemName:"testtube.2").foregroundStyle(Theme.green)}
                    else if group == "", let color {Circle().fill(Color(plotRGB:color)).frame(width:10,height:10)}
                    Text(title).lineLimit(1)
                    Spacer()
                    Text(count.formatted()).supporting().monospacedDigit()
                }.frame(height:36).contentShape(Rectangle())
            }.buttonStyle(.plain).help(title)
        }.padding(.horizontal,10)
            .background(scope == group || (group != nil && targeted == group) ? Theme.pale : .clear,in:RoundedRectangle(cornerRadius:7))
            .contentShape(Rectangle())
        return Group {
            if let group {
                row.overlay {
                    if targeted == group {RoundedRectangle(cornerRadius:7).strokeBorder(Theme.green,lineWidth:1.5)}
                }
                .dropDestination(for:SampleDrag.self) { items,_ in
                    guard m.moveSamples(items,to:group) else {return false}
                    chosen.removeAll()
                    return true
                } isTargeted: { over in
                    if over {targeted = group} else if targeted == group {targeted = nil}
                }
                .contextMenu {
                    if !group.isEmpty && count == 0 {
                        Button(m.tr("Delete empty group","删除空分组")) {
                            m.setGroupColor(nil,for:group)
                        }.disabled(m.importing || m.busy != nil)
                    }
                }
            } else {row}
        }
    }
    private var sidebar:some View {
        let colors = m.project.groupPalette
        let counts = Dictionary(grouping:names,by:{$0}).mapValues(\.count)
        return VStack(alignment:.leading,spacing:12) {
            HStack {
                Text(m.tr("Sample groups","样本分组")).sectionHeading()
                Spacer()
                Button(action:m.importPanel) {Image(systemName:"square.and.arrow.down").barIcon()}
                    .help(m.tr("Import FCS","导入 FCS")).buttonStyle(.plain).disabled(m.importing)
            }.padding(.leading,10)
            Button {
                draft = ""
                draftColor = Color(plotRGB:m.project.nextGroupColor)
                creating = true
            } label: {
                Label(m.tr("New group","新建分组"),systemImage:"plus").frame(maxWidth:.infinity)
            }.buttonStyle(ActionStyle()).disabled(m.importing || m.busy != nil)
                .popover(isPresented:$creating) {newGroup}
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
            Text(m.tr("Drag samples to a group or to Ungrouped. Click a color to edit it.",
                      "将样本拖入分组或「未分组」。点色块可修改分组颜色。")).supporting().fixedSize(horizontal:false,vertical:true).padding(9)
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
    private func table(_ rows:[SampleTableRow]) -> some View {
        Table(of:SampleTableRow.self,selection:$chosen,sortOrder:columnOrder) {
            TableColumn(title(.name),sortUsing:SampleTableSort(field:.name)) { row in
                HStack(spacing:7) {
                    if field == .well {
                        Text(row.well ?? "—").monospaced().foregroundStyle(Theme.muted).frame(width:30)
                    }
                    Text(row.label).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(row.file)
                }
            }.width(min:150,ideal:154)
            TableColumn(title(.group),sortUsing:SampleTableSort(field:.group)) { row in
                HStack(spacing:7) {
                    Circle().fill(Color(plotRGB:row.color)).frame(width:9,height:9)
                    Text(m.groupLabel(row.group)).lineLimit(1)
                }
            }.width(min:100,ideal:104,max:230)
            TableColumn(title(.acquired),sortUsing:SampleTableSort(field:.acquired)) { row in
                Text(row.acquired.formatted()).monospacedDigit()
            }.width(108)
            TableColumn(title(.gating),sortUsing:SampleTableSort(field:.gating)) { row in
                if row.gating == .pending {Text(m.tr("Updating…","更新中…")).supporting()}
                else {Text(row.gating == .shared ? m.tr("Shared","共用门") : m.tr("Independent","独立门"))}
            }.width(94)
        } rows: {
            ForEach(rows) { row in
                TableRow(row).draggable(SampleDrag(fingerprint:frame.samples[row.id].sha))
            }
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
            sidebar.onChange(of:groups) { _,values in
                if let scope, !scope.isEmpty, !values.contains(scope) {self.scope = nil}
            }
            VStack(spacing:0) {
                HStack(spacing:14) {
                    Text(scope.map(m.groupLabel) ?? m.tr("All samples","全部样本")).sectionHeading().lineLimit(1)
                    Text(rows.count.formatted()).supporting()
                    Spacer()
                    sortMenu
                    SearchField(placeholder:m.tr(standalone ? "Search" : "Find sample","搜索样本"),text:$search).frame(maxWidth:215)
                    Button(m.tr("Select shown","全选可见")) {chosen = Set(rows.map(\.id))}
                    Button(m.tr("Deselect","取消选择")) {chosen.removeAll()}.disabled(chosen.isEmpty)
                    if !standalone {
                        Button {m.popBoard()} label:{Image(systemName:"macwindow.on.rectangle")}
                            .help(m.tr("Open in a new window","在新窗口打开"))
                    }
                }.buttonStyle(.plain).foregroundStyle(Theme.green).padding(.horizontal,20).frame(height:Theme.bar)
                Divider()
                // Rebuild the native table on a new sort. Moving many selected rows
                // in place can reenter NSTableView's delegate during redisplay.
                table(rows)
                    .id(sort)
                    .onChange(of:Set(rows.map(\.id))) { _,ids in chosen.formIntersection(ids) }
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
