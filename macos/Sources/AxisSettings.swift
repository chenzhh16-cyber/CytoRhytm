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
    func scaleName(_ key: String) -> String {
        if key.hasPrefix("wsp:") {
            return "WSP " + (key.split(separator:":").dropFirst().first.map(String.init) ?? "")
        }
        switch key {
        case "linear": return tr("Linear","线性")
        case "log10": return "Log"
        case "asinh": return "asinh"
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
        }.buttonStyle(.plain).help(m.tr("Axes","坐标范围"))
        .popover(isPresented:$shown) { AxisSettings(m:m,frame:frame,visible:$shown) }
    }
}

private struct AxisDraft {
    let name: String
    let rail: [Double]
    var lo,hi,scale: String
    var automatic: Bool
    init(_ name:String, _ axis:Domain, _ doc:Project) {
        self.name = name
        scale = doc.scales[name] ?? "linear"
        automatic = doc.fitGate == true || doc.ranges?[name] == nil
        lo = String(format:"%.10g",axis.minimum); hi = String(format:"%.10g",axis.maximum)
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
        return positive.count > 1 ? positive : [0.01,1,10,100,1000,10000,100000]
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
                if left { axis.lo = String(format:"%.8g",axis.number(min(t,b-0.001))) }
                else { axis.hi = String(format:"%.8g",axis.number(max(t,a+0.001))) }
            }.onEnded { _ in draggingLow = nil })
        }.frame(height:26)
    }
}

private struct AxisSettings: View {
    @ObservedObject var m: Workspace
    let frame: Frame
    @Binding var visible: Bool
    @State private var edits: [AxisDraft] = []
    private func input(_ text:Binding<String>, _ i:Int, _ placeholder:String) -> some View {
        TextField(placeholder,text:Binding(get:{text.wrappedValue},set:{ value in
            text.wrappedValue = value.replacingOccurrences(of:",",with:".")
            edits[i].automatic = false
        })).monospacedDigit().frame(width:103).textFieldStyle(.roundedBorder)
    }
    private func row(_ i: Int) -> some View {
        VStack(alignment:.leading,spacing:9) {
            HStack {
                Text((i == 0 ? "X   " : "Y   ") + m.label(edits[i].name)).lineLimit(1).sectionHeading()
                Spacer()
                Toggle(m.tr("Automatic","自动范围"),isOn:$edits[i].automatic)
            }
            Picker("",selection:$edits[i].scale) {
                if let saved = m.project.scales[edits[i].name], saved.hasPrefix("wsp:") {
                    Text("WSP").tag(saved)
                }
                ForEach(["linear","log10","logicle","wide","asinh"],id:\.self) { value in
                    Text(m.scaleName(value)).tag(value)
                }
            }.pickerStyle(.segmented).labelsHidden()
            HStack {
                input($edits[i].lo,i,"Min")
                DualSlider(axis:$edits[i])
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
                Button(m.tr("Initial range","初始范围")) { visible = false; m.setFullRange(false) }
                Button(m.tr("Full range","完整范围")) { visible = false; m.setFullRange(true) }
                Button(m.tr("Fit current gate","适配当前门")) { visible = false; m.setGateFit(true) }
                Spacer()
                Button(m.tr("Cancel","取消")) { visible = false }.keyboardShortcut(.cancelAction)
                Button(m.tr("Apply","应用")) {
                    visible = false
                    m.configureAxes(edits.map(\.name),edits.map(\.scale),edits.map(\.limits))
                }.keyboardShortcut(.defaultAction).disabled(!edits.allSatisfy(\.valid))
            }
        }.padding(17).frame(width:540).tint(Theme.green)
        .onAppear {
            let names = m.project.isHistogram ? [m.project.x] : [m.project.x,m.project.y]
            edits = names.enumerated().map { i,name in AxisDraft(name,frame.axes[i],m.project) }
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
