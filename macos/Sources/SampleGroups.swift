import SwiftUI

extension Workspace {
    func groupLabel(_ name:String) -> String {name.isEmpty ? tr("Ungrouped","未分组") : name}
}

struct SampleGroupsButton:View {
    @ObservedObject var m:Workspace
    let frame:Frame
    @State private var editing = false
    var body:some View {
        Button {editing = true} label: {
            Label(m.tr("Sample groups","样本分组"),systemImage:"person.2")
        }.buttonStyle(.plain).foregroundStyle(Theme.green)
        .disabled(m.importing || m.busy != nil)
        .popover(isPresented:$editing) {SampleGroupEditor(m:m,frame:frame)}
    }
}

private struct SampleGroupEditor:View {
    @ObservedObject var m:Workspace
    let frame:Frame
    @State private var chosen = Set<Int>()
    @State private var name = ""
    @State private var search = ""
    @Environment(\.dismiss) private var dismiss
    private var visible:[Int] {
        frame.samples.indices.filter {search.isEmpty || frame.samples[$0].label.localizedCaseInsensitiveContains(search)}
    }
    private func apply(_ value:String) {
        m.assignSampleGroup(value,to:chosen)
        dismiss()
    }
    var body:some View {
        let names = m.project.groupNames
        let existing = Set(names).subtracting([""]).sorted()
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text(m.tr("Sample groups","样本分组")).font(.headline)
                Text("\(chosen.count) / \(names.count)").supporting()
                Spacer()
                Button(m.tr("Select shown","全选可见")) {chosen.formUnion(visible)}
                Button(m.tr("Deselect","取消选择")) {chosen.removeAll()}
            }
            SearchField(placeholder:m.tr("Find sample","搜索样本"),text:$search)
            ScrollView {
                LazyVStack(spacing:6) {
                    ForEach(visible,id:\.self) { i in
                        Toggle(isOn:Binding(get:{chosen.contains(i)},set:{ checked in
                            if checked {chosen.insert(i)} else {chosen.remove(i)}
                        })) {
                            HStack {
                                Text(frame.samples[i].label).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(m.groupLabel(names[i])).lineLimit(1).foregroundStyle(Theme.muted)
                            }
                        }.help(frame.samples[i].file)
                    }
                }.padding(3)
            }.frame(height:230).toggleStyle(.checkbox).tint(Theme.green)
            Divider()
            HStack {
                TextField(m.tr("Group name","输入组名"),text:$name)
                if !existing.isEmpty {
                    Menu(m.tr("Existing","已有分组")) {
                        ForEach(existing,id:\.self) {group in Button(group){name = group}}
                    }.fixedSize()
                }
                if let wsp = m.project.wspGroups, !wsp.isEmpty {
                    Menu("FlowJo") {
                        ForEach(wsp.keys.sorted(),id:\.self) { group in
                            Button(group) {
                                name = group
                                let fingerprints = Set(wsp[group] ?? [])
                                chosen = Set(frame.samples.indices.filter{fingerprints.contains(frame.samples[$0].sha)})
                            }
                        }
                    }.fixedSize().help(m.tr("Select members of a WSP group","选中 WSP 组内样本并填入组名"))
                }
            }
            HStack {
                Button(m.tr("Clear group","清空分组")) {apply("")}.disabled(chosen.isEmpty)
                Spacer()
                Button(m.tr("Cancel","取消")) {dismiss()}.keyboardShortcut(.cancelAction)
                Button(m.tr("Apply","应用")) {apply(name)}.keyboardShortcut(.defaultAction)
                    .disabled(chosen.isEmpty || name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            }
        }.padding(18).frame(width:425)
    }
}
