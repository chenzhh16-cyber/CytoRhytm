import SwiftUI

extension MapFilter {
    private func toggling<T>(_ value:T, in current:Set<T>, make:(Set<T>)->Emphasis) -> Emphasis? {
        var next = current
        if !next.insert(value).inserted {next.remove(value)}
        return next.isEmpty ? nil : make(next)
    }
    var emphasizedSamples:Set<Int> {
        if case .samples(let ids) = emphasis {return ids}
        return []
    }
    var emphasizedGroups:Set<String> {
        if case .groups(let names) = emphasis {return names}
        return []
    }
    var emphasizedClusters:Set<Int> {
        if case .clusters(let ids) = emphasis {return ids}
        return []
    }
    var intensityTick:Int {
        if case .intensity(let tick) = emphasis {return tick}
        return 0
    }
    func intensityLabel(_ scale:MapColorScale) -> String? {
        guard intensityTick > 0, scale.values.indices.contains(intensityTick) else {return nil}
        return "≥ " + scale.values[intensityTick].formatted(.number.precision(.significantDigits(1...5)))
    }
    func legendColor(_ rgb:UInt32, sample:Int? = nil, group:String? = nil, cluster:Int? = nil) -> UInt32 {
        switch emphasis {
        case .samples(let ids): return sample.map(ids.contains) == false ? LinkedMap.dimColor : rgb
        case .groups(let names): return group.map(names.contains) == false ? LinkedMap.dimColor : rgb
        case .clusters(let ids): return cluster.map(ids.contains) == false ? LinkedMap.dimColor : rgb
        default: return rgb
        }
    }
    mutating func toggleSample(_ id:Int) {
        guard color.isEmpty else {return}
        emphasis = toggling(id,in:emphasizedSamples,make:Emphasis.samples)
    }
    mutating func toggleGroup(_ name:String) {
        guard color == Self.byGroup else {return}
        emphasis = toggling(name,in:emphasizedGroups,make:Emphasis.groups)
    }
    mutating func toggleCluster(_ id:Int) {
        guard color == Self.byCluster else {return}
        emphasis = toggling(id,in:emphasizedClusters,make:Emphasis.clusters)
    }
}

struct MapHighlights:View {
    @ObservedObject var m:Workspace
    let frame:Frame, map:LinkedMap, run:Embedding
    @State private var search = ""
    private var filter:MapFilter {map.filter}
    private var title:String {
        switch filter.color {
        case "": return m.tr("Highlight samples","高亮样本")
        case MapFilter.byGroup: return m.tr("Highlight groups","高亮分组")
        case MapFilter.byCluster: return m.tr("Highlight clusters","高亮聚类簇")
        default: return m.tr("Channel intensity","通道强度")
        }
    }
    private func matches(_ label:String) -> Bool {
        search.isEmpty || label.localizedCaseInsensitiveContains(search)
    }
    private func row(_ label:String, color:UInt32? = nil, count:Int? = nil, active:Bool,
                     action:@escaping ()->Void) -> some View {
        Button(action:action) {
            HStack(spacing:9) {
                if let color {
                    Circle().fill(Color(plotRGB:color)).frame(width:10,height:10)
                        .overlay(Circle().strokeBorder(Theme.ink.opacity(0.12)))
                }
                Text(label).lineLimit(1).truncationMode(.middle)
                Spacer(minLength:2)
                if let count {Text(count.formatted()).supporting().monospacedDigit()}
                Image(systemName:active ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(active ? Theme.green : Theme.muted.opacity(0.45))
            }.padding(.horizontal,10).frame(height:33)
                .background(active ? Theme.pale : .clear,in:RoundedRectangle(cornerRadius:7))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).help(label).accessibilityAddTraits(active ? .isSelected : [])
    }
    @ViewBuilder private var choices:some View {
        let indices = run.options.indices.filter(map.includes)
        switch filter.color {
        case "":
            ForEach(indices,id:\.self) { i in
                let name = frame.samples[i].label
                if matches(name) {
                    row(name,color:LinkedMap.tubes[i % LinkedMap.tubes.count],count:map.totals[i] ?? 0,
                        active:filter.emphasizedSamples.contains(i)) {m.filterMap{$0.toggleSample(i)}}
                }
            }
        case MapFilter.byGroup:
            let groups = Dictionary(grouping:indices,by:{map.sampleGroups[$0]})
            ForEach(groups.keys.sorted{$0.localizedStandardCompare($1) == .orderedAscending},id:\.self) { name in
                if matches(m.groupLabel(name)) {
                    let count = groups[name]?.reduce(0){$0 + (map.totals[$1] ?? 0)}
                    row(m.groupLabel(name),color:map.groupPalette[name],count:count,
                        active:filter.emphasizedGroups.contains(name)) {m.filterMap{$0.toggleGroup(name)}}
                }
            }
        case MapFilter.byCluster:
            ForEach(map.groupTotals.keys.sorted(),id:\.self) { id in
                let label = id == 0 ? m.tr("Unassigned","未分簇") : m.project.cluster?.options.group(id-1) ?? "C\(id)"
                if matches(label) {
                    row(label,color:LinkedMap.clusterColor(id),count:map.groupTotals[id],
                        active:filter.emphasizedClusters.contains(id)) {m.filterMap{$0.toggleCluster(id)}}
                }
            }
        default:
            ForEach(frame.channels) { c in
                if matches(c.label) {
                    row(c.label,active:filter.channel == c.name) {m.filterMap{$0.color = c.name}}.id(c.name)
                }
            }
        }
    }
    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Text(title).sectionHeading()
                Spacer()
                Button(m.tr("Reset","重置")) {m.filterMap{$0.emphasis = nil}}
                    .buttonStyle(.plain).foregroundStyle(Theme.green).disabled(filter.emphasis == nil)
            }.padding(.horizontal,6)
            if let scale = map.rows.colorScale, scale.values.count == 5 {
                Picker(m.tr("Highlight","高亮"),selection:Binding(get:{filter.intensityTick},set:{ tick in
                    m.filterMap{$0.emphasis = tick == 0 ? nil : .intensity(tick)}
                })) {
                    Text(m.tr("All values","全部强度")).tag(0)
                    ForEach(1...3,id:\.self) { i in
                        Text("≥ " + scale.values[i].formatted(.number.precision(.significantDigits(1...5)))).tag(i)
                    }
                }
            }
            SearchField(placeholder:m.tr("Search","搜索"),text:$search)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing:2) {choices}
                }.onChange(of:filter.channel,initial:true) { _,channel in
                    if !channel.isEmpty {proxy.scrollTo(channel,anchor:.center)}
                }
            }
            Text(m.tr("Grey events still count in brush selections.","灰色事件仍参与框选和统计。"))
                .supporting().fixedSize(horizontal:false,vertical:true).padding(.horizontal,6)
        }.padding(14).workbenchRail()
    }
}
