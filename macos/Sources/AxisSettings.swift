import SwiftUI

struct ScaleControl: View {
    @ObservedObject var m: Workspace
    let name: String
    let domain: Domain
    @State private var visible = false
    var body: some View {
        Button { visible = true } label: {
            HStack(spacing:4) {
                Text(m.scaleName(m.project.scales[name] ?? "linear"))
                Image(systemName:"chevron.down").font(.system(size:9,weight:.medium))
            }.font(.system(size:11.5,weight:.medium))
                .foregroundStyle(m.project.fitGate == true || m.project.ranges?[name] != nil ? Theme.green : Theme.muted)
                .padding(.horizontal,7).frame(height:30).contentShape(Rectangle())
        }.buttonStyle(.plain).fixedSize().help(m.tr("Scale and limits","标度与范围"))
            .popover(isPresented:$visible) {
                if let frame = m.frame { AxisSettings(m:m,frame:frame,visible:$visible) }
            }
    }
}

extension Workspace {
    func axisScaleKeys(_ name: String) -> [String] {
        var keys = ["linear","log10","logicle","wide","asinh"]
        let role = frame?.channels.first { $0.name == name }?.role
        if role == "fsc" || role == "ssc" || project.scales[name] == "scatterAsinh" {
            keys.append("scatterAsinh")
        }
        return keys
    }

    func scaleName(_ key: String) -> String {
        if key.hasPrefix("wsp:") {
            return "WSP " + (key.split(separator:":").dropFirst().first.map(String.init) ?? "")
        }
        switch key {
        case "linear": return tr("Linear","线性")
        case "log10": return "Log"
        case "asinh": return "asinh"
        case "scatterAsinh": return "asinh 2¹⁸"
        case "wide": return tr("Wide Logicle","宽 Logicle")
        default: return "Logicle"
        }
    }
}

struct AxisRangeButton: View {
    @ObservedObject var m: Workspace
    let frame: Frame
    @State private var shown = false
    var body: some View {
        Button { shown = true } label: {
            Image(systemName:"slider.horizontal.3").barIcon()
                .foregroundStyle(shown ? Theme.green : Theme.muted)
        }.buttonStyle(.plain).help(m.tr("Axes","坐标轴设置"))
        .popover(isPresented:$shown) { AxisSettings(m:m,frame:frame,visible:$shown) }
    }
}

private func formatLimit(_ value: Double) -> String {
    guard value.isFinite else { return "" }
    if abs(value) >= 100 { return String(format:"%.0f",value.rounded()) }
    return String(format:"%.4g",value)
}

private struct AxisDraft {
    let name: String
    let wspScale: String?
    let rail: [Double]
    var lo,hi,scale: String
    var automatic: Bool
    init(_ name:String, _ axis:Domain, _ doc:Project) {
        self.name = name
        wspScale = doc.wspScale(for:name)
        scale = doc.scales[name] ?? "linear"
        automatic = doc.fitGate == true || doc.ranges?[name] == nil
        // Opening the editor or changing the other axis must not round a
        // saved range (including imported WSP limits).
        if !automatic, let saved = doc.ranges?[name], saved.count == 2 {
            lo = String(saved[0]); hi = String(saved[1])
        } else {
            lo = formatLimit(axis.minimum); hi = formatLimit(axis.maximum)
        }
        rail = axis.rail ?? [axis.minimum,axis.maximum]
    }
    var limits: [Double]? {
        guard !automatic, let a = Double(lo), let b = Double(hi), a.isFinite, b.isFinite, b > a,
              scale != "log10" || a > 0 else { return nil }
        return [a,b]
    }
    var valid: Bool { automatic || limits != nil }
    var steps: [Double] {
        guard scale == "log10" else {return rail}
        let positive = rail.filter{$0 > 0}
        return positive.count > 1 ? positive : [1,10,100,1000,10000,100000]
    }
    func fraction(_ value:String, _ fallback:Double) -> Double {
        let values = steps
        guard let v = Double(value), v.isFinite else {return fallback}
        guard let j = values.firstIndex(where:{$0 >= v}) else {return 1}
        if j == 0 {return 0}
        return (Double(j-1)+(v-values[j-1])/(values[j]-values[j-1]))/Double(values.count-1)
    }
    func number(_ t: Double) -> Double {
        let values = steps
        let u = min(1,max(0,t))*Double(values.count-1)
        let j = min(Int(u),values.count-2)
        return values[j]+(values[j+1]-values[j])*(u-Double(j))
    }
}

private struct DualSlider: View {
    @Binding var axis: AxisDraft
    var onChange: (() -> Void)? = nil
    var onCommit: (() -> Void)? = nil
    @State private var draggingLow: Bool?
    var body: some View {
        GeometryReader { geo in
            let width = max(1,geo.size.width-16)
            let a = axis.fraction(axis.lo,0), b = axis.fraction(axis.hi,1)
            ZStack(alignment:.leading) {
                Capsule().fill(Theme.border).frame(height:4)
                Capsule().fill(Theme.green).frame(width:max(0,(b-a)*width),height:4).offset(x:8+a*width)
                ForEach([a,b].indices,id:\.self) { i in
                    Circle().fill(.white).overlay(Circle().stroke(Theme.green,lineWidth:1.5))
                        .frame(width:15,height:15).offset(x:(i == 0 ? a : b)*width)
                }
            }.frame(height:26).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance:0).onChanged { v in
                let t = min(1,max(0,(v.location.x-8)/width))
                let left = draggingLow ?? (abs(t-a) < abs(t-b))
                draggingLow = left
                axis.automatic = false
                if left { axis.lo = formatLimit(axis.number(min(t,b-0.001))) }
                else { axis.hi = formatLimit(axis.number(max(t,a+0.001))) }
                onChange?()
            }.onEnded { _ in
                draggingLow = nil
                onCommit?()
            })
        }.frame(height:26)
    }
}

struct AxisInspector: View {
    @ObservedObject var m: Workspace
    let frame: Frame
    @Binding var open: Bool
    var showGatePath: Bool = true
    @State private var edits: [AxisDraft] = []

    private func sync() {
        let names = m.project.isHistogram ? [m.project.x] : [m.project.x,m.project.y]
        edits = names.enumerated().compactMap { i,name in
            frame.axes.indices.contains(i) ? AxisDraft(name,frame.axes[i],m.project) : nil
        }
    }
    private func commit(_ i: Int) {
        guard edits.indices.contains(i), edits[i].valid else { return }
        m.configureAxis(edits[i].name, scale:edits[i].scale, limits:edits[i].limits)
    }
    private func scaleOptions(_ draft: AxisDraft) -> [(id:String, label:String)] {
        var list: [(String,String)] = []
        if let wsp = draft.wspScale { list.append((wsp, "WSP")) }
        for key in m.axisScaleKeys(draft.name) {
            list.append((key, m.scaleName(key)))
        }
        return list
    }
    private func axisSection(_ i: Int) -> some View {
        let draft = edits[i]
        return VStack(alignment:.leading,spacing:7) {
            HStack(spacing:6) {
                Text(i == 0 ? "X" : "Y").font(.system(size:10.5,weight:.semibold))
                    .foregroundStyle(Theme.green)
                    .frame(width:17,height:17)
                    .background(Theme.pale,in:RoundedRectangle(cornerRadius:4))
                Text(m.label(draft.name)).font(.system(size:12,weight:.semibold)).lineLimit(1)
                    .truncationMode(.middle).help(m.label(draft.name))
                Spacer(minLength:4)
                if !draft.automatic {
                    Button(m.tr("Reset","恢复默认")) {
                        edits[i].automatic = true
                        commit(i)
                    }.buttonStyle(.plain).font(.system(size:10.5)).foregroundStyle(Theme.green)
                }
            }
            LazyVGrid(columns:[GridItem(.flexible(),spacing:4),GridItem(.flexible(),spacing:4),GridItem(.flexible(),spacing:4)],spacing:4) {
                ForEach(scaleOptions(draft),id:\.id) { item in
                    let active = draft.scale == item.id
                    Button {
                        guard draft.scale != item.id else { return }
                        edits[i].scale = item.id
                        edits[i].automatic = true
                        commit(i)
                    } label: {
                        Text(item.label).font(.system(size:10.5,weight:active ? .semibold : .regular))
                            .lineLimit(1).minimumScaleFactor(0.8)
                            .frame(maxWidth:.infinity).frame(height:22)
                            .foregroundStyle(active ? .white : Theme.ink)
                            .background(active ? Theme.green : Color.white,in:RoundedRectangle(cornerRadius:5))
                            .overlay(RoundedRectangle(cornerRadius:5).stroke(active ? Theme.green : Theme.border,lineWidth:1))
                    }.buttonStyle(.plain)
                }
            }
            DualSlider(axis:$edits[i],onCommit:{ commit(i) })
            HStack(spacing:5) {
                TextField("Min",text:Binding(get:{edits[i].lo},set:{ value in
                    edits[i].lo = value.replacingOccurrences(of:",",with:".")
                    edits[i].automatic = false
                })).onSubmit { commit(i) }
                    .monospacedDigit().font(.system(size:11)).textFieldStyle(.roundedBorder)
                Text("–").foregroundStyle(Theme.muted)
                TextField("Max",text:Binding(get:{edits[i].hi},set:{ value in
                    edits[i].hi = value.replacingOccurrences(of:",",with:".")
                    edits[i].automatic = false
                })).onSubmit { commit(i) }
                    .monospacedDigit().font(.system(size:11)).textFieldStyle(.roundedBorder)
            }
            if !draft.valid {
                Text(m.tr("Log needs positive min.","Log 下限需大于 0。")).font(.caption).foregroundStyle(.red)
            }
        }
    }
    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            HStack {
                Text(m.tr("Axes","坐标轴")).sectionHeading()
                Spacer()
                Button { open = false } label: {
                    Image(systemName:"xmark").font(.system(size:11,weight:.medium)).foregroundStyle(Theme.muted)
                        .frame(width:22,height:22).contentShape(Rectangle())
                }.buttonStyle(.plain).help(m.tr("Hide axis sidebar","收起坐标轴侧边栏"))
            }.padding(.horizontal,12).frame(height:38)
            Divider()
            VStack(alignment:.leading,spacing:11) {
                ForEach(edits.indices,id:\.self) { i in
                    axisSection(i)
                    if i + 1 < edits.count { Divider() }
                }
                HStack(spacing:5) {
                    Button(m.tr("Default","默认")) { m.setFullRange(false) }
                        .buttonStyle(ActionStyle(plain:m.project.fullRange == true || m.project.fitGate == true))
                    Button(m.tr("Full","完整")) { m.setFullRange(true) }
                        .buttonStyle(ActionStyle(plain:m.project.fullRange != true))
                    Button(m.tr("Fit gate","适配门")) { m.setGateFit(true) }
                        .buttonStyle(ActionStyle(plain:m.project.fitGate != true))
                }.font(.system(size:11))
            }.padding(12)
            if showGatePath && !m.project.activeGates.isEmpty {
                Divider()
                GateNavigator(m:m,width:236)
                    .padding(.horizontal,11).padding(.top,8).padding(.bottom,6)
                    .frame(maxHeight:.infinity)
            } else {
                Spacer(minLength:0)
            }
        }
        .frame(width:258)
        .background(Color(red:0.985,green:0.99,blue:0.988))
        .overlay(alignment:.leading) { Rectangle().fill(Theme.border).frame(width:1) }
        .onAppear(perform:sync)
        .onChange(of:m.viewport) { _,_ in sync() }
        .onChange(of:m.project.isHistogram) { _,_ in sync() }
    }
}

private struct AxisSettings: View {
    @ObservedObject var m: Workspace
    let frame: Frame
    @Binding var visible: Bool
    @State private var edits: [AxisDraft] = []
    @State private var lastPreview = Date.distantPast
    private func applyNow(throttled: Bool = false) {
        guard !edits.isEmpty, edits.allSatisfy(\.valid) else { return }
        if throttled {
            let now = Date()
            guard now.timeIntervalSince(lastPreview) >= 0.08, m.busy == nil else { return }
            lastPreview = now
        }
        m.configureAxes(edits.map(\.name),edits.map(\.scale),edits.map(\.limits))
    }
    private func input(_ text:Binding<String>, _ i:Int, _ placeholder:String) -> some View {
        TextField(placeholder,text:Binding(get:{text.wrappedValue},set:{ value in
            text.wrappedValue = value.replacingOccurrences(of:",",with:".")
            edits[i].automatic = false
        })).onSubmit { applyNow() }
        .monospacedDigit().frame(width:96).textFieldStyle(.roundedBorder)
    }
    private func scaleBinding(_ i: Int) -> Binding<String> {
        Binding(get:{edits[i].scale}, set:{ next in
            guard edits[i].scale != next else {return}
            edits[i].scale = next
            edits[i].automatic = true
            applyNow()
        })
    }
    private func row(_ i: Int) -> some View {
        VStack(alignment:.leading,spacing:9) {
            HStack {
                Text((i == 0 ? "X   " : "Y   ") + m.label(edits[i].name)).lineLimit(1).sectionHeading()
                Spacer()
                if edits[i].automatic {
                    Text(m.tr("Default","默认")).font(.caption).foregroundStyle(Theme.muted)
                } else {
                    Button(m.tr("Reset","恢复默认")) {
                        edits[i].automatic = true
                        applyNow()
                    }.buttonStyle(.plain).font(.caption).foregroundStyle(Theme.green)
                }
            }
            Picker("",selection:scaleBinding(i)) {
                if let wsp = edits[i].wspScale {
                    Text("WSP").tag(wsp)
                }
                ForEach(m.axisScaleKeys(edits[i].name),id:\.self) { value in
                    Text(m.scaleName(value)).tag(value)
                }
            }.pickerStyle(.segmented).labelsHidden()
            HStack {
                input($edits[i].lo,i,"Min")
                DualSlider(axis:$edits[i], onChange:{ applyNow(throttled:true) }, onCommit:{ applyNow() })
                input($edits[i].hi,i,"Max")
            }
            if !edits[i].valid {
                Text(m.tr("Check minimum and maximum. Log needs positive values.","请检查上下限，Log 的下限需大于零。")).font(.caption).foregroundStyle(.red)
            }
        }
    }
    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            ForEach(edits.indices,id:\.self) { i in row(i); Divider() }
            HStack {
                Button(m.tr("Default","默认范围")) { m.setFullRange(false) }
                Button(m.tr("Full","完整范围")) { m.setFullRange(true) }
                Button(m.tr("Fit gate","适配当前门")) { m.setGateFit(true) }
                Spacer()
                Button(m.tr("Done","完成")) {
                    applyNow()
                    visible = false
                }.keyboardShortcut(.defaultAction).disabled(!edits.allSatisfy(\.valid))
            }
        }.padding(16).frame(width:520).tint(Theme.green)
        .onAppear {
            let names = m.project.isHistogram ? [m.project.x] : [m.project.x,m.project.y]
            edits = names.enumerated().map { i,name in AxisDraft(name,frame.axes[i],m.project) }
        }
        .onChange(of:m.viewport) { _,_ in
            guard let f = m.frame else { return }
            let names = m.project.isHistogram ? [m.project.x] : [m.project.x,m.project.y]
            for i in edits.indices where names.indices.contains(i) && f.axes.indices.contains(i) &&
                (edits[i].automatic || m.project.fitGate == true || m.project.ranges?[names[i]] == nil) {
                edits[i] = AxisDraft(names[i],f.axes[i],m.project)
            }
        }
    }
}

struct PlotSizeMenu: View {
    @ObservedObject var m: Workspace
    var body: some View {
        Menu {
            Section(m.tr("Plot size","图形大小")) {
                ForEach([0.60,0.75,0.90,1.0],id:\.self) { z in
                    Button { m.resizePlot(zoom:z,dots:m.project.dotSize) } label: {
                        let label = z == 1 ? m.tr("Fit","适应窗口") : "\(Int(z*100))%"
                        if m.project.zoom == z { Label(label,systemImage:"checkmark") } else { Text(label) }
                    }
                }
            }
            if !m.project.isHistogram {
                Section(m.tr("Point size","散点大小")) {
                    ForEach([0.65,1.0,1.5,2.0],id:\.self) { dots in
                        Button { m.resizePlot(zoom:m.project.zoom,dots:dots) } label: {
                            let label = "\(Int(dots*100))%"
                            if m.project.dotSize == dots { Label(label,systemImage:"checkmark") } else { Text(label) }
                        }
                    }
                }
            }
        } label: {
            Image(systemName:"arrow.up.left.and.arrow.down.right").frame(width:27,height:30).contentShape(Rectangle())
        }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .foregroundStyle(Theme.muted).help(m.tr("Plot and point size","图形与散点大小"))
    }
}
