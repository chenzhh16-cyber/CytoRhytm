import SwiftUI

enum Theme {
    static let rail: CGFloat = 280
    static let header: CGFloat = 58
    static let bar: CGFloat = 54
    static func adaptive(_ light:Int, _ dark:Int) -> Color {
        func rgb(_ value:Int) -> NSColor {
            NSColor(srgbRed:CGFloat(value >> 16)/255,green:CGFloat(value >> 8 & 255)/255,
                    blue:CGFloat(value & 255)/255,alpha:1)
        }
        let day = rgb(light), night = rgb(dark)
        return Color(nsColor:NSColor(name:nil) { appearance in
            appearance.bestMatch(from:[.aqua,.darkAqua]) == .darkAqua ? night : day
        })
    }
    static let surface = adaptive(0xffffff,0x202629)
    static let background = adaptive(0xf3f6f7,0x191e21)
    static let green = adaptive(0x06685e,0x72d9c6)
    static let onGreen = adaptive(0xffffff,0x10332d)
    static let brand = green
    static let pale = adaptive(0xdfeae9,0x244440)
    static let ink = adaptive(0x19252d,0xedf3f5)
    static let muted = adaptive(0x596975,0xacbbc3)
    static let border = adaptive(0xdee5e8,0x3c484f)
    static let grid = adaptive(0xe5ecef,0x354147)
    static let spectrum = Raster.ramp.map {
        Color(.sRGB,red:Double($0.x)/255,green:Double($0.y)/255,blue:Double($0.z)/255)
    }
}
func percent(_ value: Double?) -> String {
    guard let value else { return "—" }
    return value == 100 ? "100%" : String(format:"%.2f%%",value)
}
struct Mark: View {
    var body: some View {
        Canvas { ctx, size in
            let s = size.width / 32
            for (x,y,r) in [(6.0,10.0,2.7),(13.5,5,3.3),(22.5,6,2.4),(26,13,1.6),(5.5,19,3.4),
                            (14.5,15,4.5),(22.5,21,3.5),(11,26.5,2.4),(19,27,1.5)] {
                ctx.fill(Path(ellipseIn:CGRect(x:(x-r)*s,y:(y-r)*s,width:r*s*2,height:r*s*2)), with:.foreground)
            }
        }.aspectRatio(1,contentMode:.fit)
    }
}
struct ActionStyle: ButtonStyle {
    var primary = false
    var plain = false
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size:13,weight:.medium))
            .foregroundStyle(primary ? Theme.onGreen : Theme.ink)
            .padding(.horizontal,plain ? 5 : 12).frame(height:33)
            .background(primary ? Theme.green : (plain ? Color.clear : Theme.surface), in:RoundedRectangle(cornerRadius:8))
            .overlay(RoundedRectangle(cornerRadius:8).strokeBorder(primary || plain ? .clear : Theme.border))
            .contentShape(Rectangle()).opacity(!enabled ? 0.44 : (configuration.isPressed ? 0.64 : 1))
    }
}
private struct SidebarHidden: EnvironmentKey {
    static let defaultValue = false
}
extension EnvironmentValues {
    var sidebarHidden: Bool {
        get { self[SidebarHidden.self] }
        set { self[SidebarHidden.self] = newValue }
    }
}

// Keep the sidebar mounted so toggling it never resets partially configured analyses.
private struct WorkbenchRail: ViewModifier {
    @Environment(\.sidebarHidden) var hidden
    func body(content: Content) -> some View {
        content.frame(width:Theme.rail).frame(maxHeight:.infinity,alignment:.top)
            .background(Theme.background)
            .overlay(alignment:.trailing) { Rectangle().fill(Theme.border).frame(width:1) }
            .frame(width:hidden ? 0 : Theme.rail,alignment:.leading).clipped()
            .allowsHitTesting(!hidden).accessibilityHidden(hidden).disabled(hidden)
    }
}
extension View {
    func workbenchRail() -> some View { modifier(WorkbenchRail()) }
    func canvasPane() -> some View {
        frame(maxWidth:.infinity,maxHeight:.infinity).background(Theme.surface)
    }
    func sectionHeading() -> some View { font(.system(size:14,weight:.semibold)).foregroundColor(Theme.ink) }
    func supporting() -> some View { font(.system(size:12)).foregroundColor(Theme.muted) }
    func quietMenu() -> some View {
        menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
    }
    func barIcon(_ size: CGFloat = 14) -> some View {
        font(.system(size:size,weight:.medium)).frame(width:30,height:30).contentShape(Rectangle())
    }
    func tabIndicator(_ selected:Bool) -> some View {
        foregroundStyle(selected ? Theme.green : Theme.muted)
            .overlay(alignment:.bottom) {
                if selected { Capsule().fill(Theme.green).frame(height:2).padding(.horizontal,7) }
            }.contentShape(Rectangle()).accessibilityAddTraits(selected ? .isSelected : [])
    }
}
struct SearchField: View {
    let placeholder: String
    @Binding var text: String
    var autofocus = false
    @FocusState private var focused: Bool
    @Environment(\.locale) private var locale
    var body: some View {
        HStack(spacing:7) {
            Image(systemName:"magnifyingglass").foregroundStyle(Theme.muted)
            TextField(placeholder,text:$text).textFieldStyle(.plain).focused($focused)
            if !text.isEmpty {
                Button {text = ""} label:{Image(systemName:"xmark.circle.fill").foregroundStyle(Theme.muted)}
                    .buttonStyle(.plain).accessibilityLabel(locale.language.languageCode?.identifier == "zh" ? "清除" : "Clear")
            }
        }.padding(.horizontal,9).frame(height:30)
        .background(Theme.surface,in:RoundedRectangle(cornerRadius:7))
        .overlay(RoundedRectangle(cornerRadius:7).strokeBorder(focused ? Theme.green : Theme.border).allowsHitTesting(false))
        .task { if autofocus { await Task.yield(); focused = true } }
    }
}

struct NavigationRail: View {
    @ObservedObject var m: Workspace
    let f: Frame
    @AppStorage("sampleRailFraction") private var fraction: Double = 0.49
    @State private var initialFraction: Double?
    @State private var searching = false
    @State private var search = ""
    @State private var hoveredGate: String?
    @State private var targetedGroup:String?
    private var sortMenu: some View {
        Menu {
            Picker(m.tr("Sort by","排序方式"),selection:$m.tubeSort.field) {
                Text(m.tr("Sample name","样本名称")).tag(SampleTableSort.Field.name)
                Text(m.tr("Group","分组")).tag(SampleTableSort.Field.group)
                Text(m.tr("Import order","导入顺序")).tag(SampleTableSort.Field.imported)
            }.pickerStyle(.inline)
            Divider()
            Picker(m.tr("Direction","顺序"),selection:$m.tubeSort.order) {
                Text(m.tr("Ascending","升序")).tag(SortOrder.forward)
                Text(m.tr("Descending","降序")).tag(SortOrder.reverse)
            }.pickerStyle(.inline)
        } label: {
            HStack(spacing:4) {
                Image(systemName:m.tubeSort.order == .forward ? "arrow.up" : "arrow.down")
                Text(m.tubeSort.field == .group ? m.tr("Group","分组") :
                     m.tubeSort.field == .imported ? m.tr("Import","导入") : m.tr("Name","名称"))
            }.font(.system(size:12))
        }.quietMenu().fixedSize().help(m.tr("Sort samples","样本排序"))
    }
    private var groupTargets:some View {
        let groups = m.project.orderedGroups, palette = m.project.groupPalette
        return ScrollView(.horizontal) {
            HStack(spacing:6) {
                ForEach(groups + [""],id:\.self) { group in
                    HStack(spacing:5) {
                        Circle().fill(Color(plotRGB:palette[group]!)).frame(width:8,height:8)
                        Text(verbatim:m.groupLabel(group)).font(.system(size:12)).fixedSize()
                    }.padding(.horizontal,9).frame(height:26)
                        .background(targetedGroup == group ? Theme.pale : Theme.surface,in:Capsule())
                        .overlay(Capsule().strokeBorder(targetedGroup == group ? Theme.green : Theme.border))
                        .contentShape(Capsule())
                        .dropDestination(for:SampleDrag.self) { items,_ in m.moveSamples(items,to:group) }
                        isTargeted: { over in
                            if over {targetedGroup = group} else if targetedGroup == group {targetedGroup = nil}
                        }
                        .help(m.tr("Drag a sample here to change its group","将样本拖到此处更改分组"))
                }
            }.padding(.horizontal,12)
        }.frame(height:32)
    }
    private var matches: [Int] {
        let key = search.trimmingCharacters(in:.whitespacesAndNewlines)
        return m.tubeOrder.filter { key.isEmpty || f.samples[$0].label.localizedCaseInsensitiveContains(key)
            || m.project.sampleGroups?[f.samples[$0].sha]?.localizedCaseInsensitiveContains(key) == true
            || URL(fileURLWithPath:f.samples[$0].file).lastPathComponent.localizedCaseInsensitiveContains(key) }
    }
    private var sampleList: some View {
        VStack(spacing:4) {
            HStack {
                Text(m.tr("Samples","样本")).sectionHeading()
                Text(f.samples.count.formatted()).supporting().monospacedDigit()
                if let batch = m.batch { ProgressView(value:Double(batch.next),total:Double(batch.urls.count)).frame(width:56) }
                Spacer(minLength:0)
                sortMenu
                Button {
                    searching.toggle()
                    if !searching { search = "" }
                } label: {
                    Image(systemName:searching ? "xmark" : "magnifyingglass").frame(width:24,height:24).contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(Theme.muted)
                    .help(searching ? m.tr("Close search","关闭搜索") : m.tr("Find sample","搜索样本"))
                Button(action:m.importPanel) { Image(systemName:"plus").fontWeight(.medium).frame(width:24,height:24).contentShape(Rectangle()) }
                    .buttonStyle(.plain).help(m.tr("Add samples from this panel and apply the gate tree","添加同面板样本并应用门树"))
            }.padding(.horizontal,20).padding(.top,14)
            if searching {
                SearchField(placeholder:m.tr("Find sample","搜索样本"),text:$search,autofocus:true)
                    .padding(.horizontal,12).padding(.top,4)
                    .onExitCommand {search = ""; searching = false}
            }
            if !m.project.orderedGroups.isEmpty {groupTargets}
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing:1) {
                        let results = matches
                        if results.isEmpty {Text(m.tr("No matching samples","没有匹配的样本")).supporting().padding(8)}
                        ForEach(results, id:\.self) { i in
                            let sample = f.samples[i], active = i == m.project.selected
                            Button { m.choose(sample:i) } label: {
                                HStack(spacing:9) {
                                    if m.project.strategy(i) != nil {
                                        Image(systemName:"person.crop.square").foregroundStyle(Theme.green)
                                            .help(m.tr("Independent gates","独立门树"))
                                    } else {
                                        Image(systemName:"testtube.2").foregroundStyle(active ? Theme.green : Theme.muted)
                                    }
                                    VStack(alignment:.leading,spacing:0) {
                                        Text(sample.label).font(.system(size:13.5,weight:active ? .semibold : .regular))
                                            .lineLimit(1).truncationMode(.middle)
                                        if let group = m.project.sampleGroups?[sample.sha] {
                                            Text(group).font(.system(size:10)).foregroundStyle(Theme.muted).lineLimit(1)
                                        }
                                    }
                                    Spacer(minLength:1)
                                    if sample.pending == true {
                                        Image(systemName:"clock").foregroundStyle(Theme.muted)
                                            .help(m.tr("Select to calculate now","正在后台统计，点选可优先计算"))
                                    }
                                    Text(sample.stats[0].count.formatted()).monospacedDigit().font(.system(size:12,weight:active ? .semibold : .regular))
                                        .foregroundStyle(active ? Theme.green : Theme.muted)
                                }.padding(.horizontal,11).frame(height:35).foregroundColor(active ? Theme.green : Theme.ink)
                                    .background(active ? Theme.pale : Color.clear, in:RoundedRectangle(cornerRadius:8))
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain).id(i).help(sample.file)
                                .contextMenu {
                                    if !m.project.orderedGroups.isEmpty {
                                        Menu(m.tr("Move to group","移到分组")) {
                                            ForEach(m.project.orderedGroups + [""],id:\.self) { group in
                                                Button(m.groupLabel(group)) {m.assignSampleGroup(group,to:[i])}
                                            }
                                        }.disabled(m.importing || m.busy != nil)
                                    }
                                    Button(m.project.strategy(i) == nil ? m.tr("Use independent gates","仅此管独立圈门") :
                                               m.tr("Rejoin shared gates","恢复共享门树")) { m.toggleStrategy(for:i) }
                                    Button(m.tr("Add to Layout","加入排图")) {m.pin(i)}
                                        .disabled(!m.project.hasPopulation(m.project.focus,in:i))
                                }
                                .draggable(RailDrag(fingerprint:sample.sha,url:URL(fileURLWithPath:m.project.paths[i])))
                        }
                    }.padding(11)
                }
                .onAppear { proxy.scrollTo(m.project.selected) }
                .onChange(of:m.project.selected) { _,i in proxy.scrollTo(i) }
                .onChange(of:m.tubeSort) { _,_ in proxy.scrollTo(m.project.selected) }
            }
        }
    }
    private func node(_ id: String, depth: Int) -> some View {
        let stat = m.sample?.stats.first { $0.id == id }
        let active = id == m.project.focus
        let type = m.project.activeGates.first(where: { $0.id == id })?.kind
        let count = stat?.count.formatted() ?? "—"
        let share = percent(stat?.pct_parent)
        return Button { m.choose(focus:id) } label: {
            HStack(spacing:5) {
                if depth > 0 {
                    Path { path in
                        path.move(to:CGPoint(x:1,y:0))
                        path.addLine(to:CGPoint(x:1,y:12))
                        path.addQuadCurve(to:CGPoint(x:6,y:17),control:CGPoint(x:1,y:17))
                        path.addLine(to:CGPoint(x:10,y:17))
                    }.stroke(Theme.muted.opacity(0.45),lineWidth:1)
                     .frame(width:10,height:34).padding(.leading,CGFloat(min(5,depth-1))*7)
                }
                if type == "membership" { Image(systemName:"circle.grid.3x3.fill").font(.caption) }
                Text(m.gateLabel(id)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength:0)
                Text(count).minimumScaleFactor(0.76).frame(width:62,alignment:.trailing)
                Text(share).minimumScaleFactor(0.86).frame(width:54,alignment:.trailing)
            }.font(.system(size:12.5,weight:active ? .semibold : .regular))
            .lineLimit(1).monospacedDigit().padding(.horizontal,10).frame(height:34)
            .foregroundStyle(active ? Theme.green : Theme.ink)
            .background(active ? Theme.pale : Color.clear,in:RoundedRectangle(cornerRadius:8)).contentShape(Rectangle())
        }.buttonStyle(.plain).id(id)
        .help([m.gateLabel(id),type == "membership" ? m.tr("Saved event set","按原始事件保存的群体") : Tool(rawValue:type ?? "")?.title(m),count,share].compactMap{$0}.joined(separator:" · "))
        .overlay(alignment:.leading) {
            if depth > 0 && hoveredGate == id {
                Button {m.delete(id)} label: {
                    Image(systemName:"trash").font(.system(size:11)).foregroundStyle(Theme.muted)
                        .frame(width:23,height:28).contentShape(Rectangle())
                }.buttonStyle(.plain).background(active ? Theme.pale : Theme.background)
                 .help(m.tr("Delete gate","删除门"))
            }
        }
        .onHover { inside in
            if inside {hoveredGate = id} else if hoveredGate == id {hoveredGate = nil}
        }
        .contextMenu {
            if depth > 0 && type != "membership" {
                Button(m.tr("Show gate on parent","在父群中查看此门")) {m.reviewGate(id)}
            }
            if depth > 0 { Button(m.tr("Delete gate and descendants","删除此门及子门"),role:.destructive) { m.delete(id) } }
        }
    }
    private var scope: some View {
        Menu {
            Button(m.project.independent ? m.tr("Rejoin shared gates","恢复共享门树") : m.tr("Edit this tube independently","仅此管独立圈门")) {m.toggleStrategy()}
            Button(m.tr("Apply this gate tree to all tubes…","将当前全部门应用到所有样本…")) {m.confirmShareTree()}
                .disabled(m.importing)
            Divider()
            Button(m.tr("Delete this branch","删除当前分支"),role:.destructive) {m.delete(m.project.focus)}
                .disabled(m.project.focus == "All")
        } label: {
            HStack(spacing:6) {
                Image(systemName:m.project.independent ? "person.crop.square" : "square.stack.3d.up")
                Text(m.project.independent || m.project.gates.isEmpty ? m.tr("This tube","仅本管") : m.scopeNote)
                Image(systemName:"chevron.down").font(.system(size:9,weight:.medium))
            }.supporting().frame(height:28).contentShape(Rectangle())
        }.quietMenu().help(m.tr("Choose independent gates or apply to all samples","切换独立圈门或应用到全部样本"))
    }
    private var tree: some View {
        VStack(spacing:0) {
            HStack(spacing:6) {
                Text(m.tr("Gates","门控")).sectionHeading()
                Spacer(minLength:2)
                scope
                if m.project.paths.count > 1, m.project.tubeGates?.isEmpty == false {
                    Button(m.tr("Apply to all","应用到全部")) { m.confirmShareTree() }
                        .buttonStyle(.plain).font(.system(size:11.5,weight:.medium))
                        .foregroundStyle(Theme.green).padding(.horizontal,7).frame(height:25)
                        .background(Theme.pale,in:RoundedRectangle(cornerRadius:6))
                        .disabled(m.importing || m.busy != nil || m.gateNaming != nil)
                        .help(m.tr("Apply this tube’s entire gate tree to all samples","将当前管的整套门树应用到所有样本"))
                }
            }.padding(.horizontal,21).frame(height:48)
            HStack(spacing:5) {
                Text(m.tr("Population","群体"))
                Spacer()
                Text(m.tr("Count","事件数")).frame(width:62,alignment:.trailing)
                Text(m.tr("% Parent","占父门")).frame(width:54,alignment:.trailing)
            }.font(.system(size:11.5)).foregroundColor(Theme.muted).padding(.horizontal,21).padding(.bottom,7)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing:1) {
                        ForEach(m.project.orderedTree(),id:\.0) { pair in node(pair.0,depth:pair.1) }
                    }.padding(.horizontal,11)
                }.onChange(of:m.project.focus,initial:true) { _,new in proxy.scrollTo(new) }
            }
        }
    }
    var body: some View {
        GeometryReader { geo in
            let available = max(1,geo.size.height-13)
            let minimum:CGFloat = (searching ? 139 : 102) + (m.project.orderedGroups.isEmpty ? 0 : 36)
            let h = min(available-163,max(minimum,available*fraction))
            VStack(spacing:0) {
                sampleList.frame(height:h)
                Rectangle().fill(Theme.border).frame(height:1).padding(.horizontal,20)
                    .frame(maxWidth:.infinity).frame(height:13).contentShape(Rectangle())
                    .onHover { inside in if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() } }
                    .gesture(DragGesture(minimumDistance:1,coordinateSpace:.global).onChanged { value in
                        if initialFraction == nil { initialFraction = h/available }
                        fraction = min((available-163)/available,max(102/available,(initialFraction ?? fraction) + value.translation.height/available))
                    }.onEnded { _ in initialFraction = nil })
                    .help(m.tr("Drag to resize samples and gates","上下拖动调整样本和门的高度"))
                tree.frame(height:available-h)
            }
        }.workbenchRail()
    }
}
