import SwiftUI

struct FigurePropertiesSheet: View {
    @ObservedObject var m: Workspace
    let frame: Frame
    let initial: Figure
    @Environment(\.dismiss) private var dismiss

    @State private var tab = 0
    @State private var style: FigureStyle
    @State private var xScale: String
    @State private var yScale: String
    @State private var xLo: String
    @State private var xHi: String
    @State private var yLo: String
    @State private var yHi: String
    @State private var customXRange: Bool
    @State private var customYRange: Bool
    @State private var plotKind: Int
    @State private var dots: Double

    private let gateColors: [(String, UInt32)] = [
        ("Ink", 0x1E2623), ("Green", 0x1B7F5C), ("Blue", 0x1D5FB8),
        ("Red", 0xC6362F), ("Purple", 0x7A3EB1), ("Orange", 0xD46B08)
    ]

    init(m: Workspace, frame: Frame, item: Figure) {
        self.m = m; self.frame = frame; self.initial = item
        _style = State(initialValue: item.style ?? FigureStyle())
        _xScale = State(initialValue: item.xScale)
        _yScale = State(initialValue: item.yScale)
        _xLo = State(initialValue: item.xLimits.map { String(format:"%.6g",$0[0]) } ?? "")
        _xHi = State(initialValue: item.xLimits.map { String(format:"%.6g",$0[1]) } ?? "")
        _yLo = State(initialValue: item.yLimits.map { String(format:"%.6g",$0[0]) } ?? "")
        _yHi = State(initialValue: item.yLimits.map { String(format:"%.6g",$0[1]) } ?? "")
        _customXRange = State(initialValue: item.xLimits != nil)
        _customYRange = State(initialValue: item.yLimits != nil)
        _plotKind = State(initialValue: item.histogram ? 2 : (item.density ? 1 : 0))
        _dots = State(initialValue: item.dots)
    }

    private func parsed(_ lo: String, _ hi: String, _ scale: String) -> [Double]? {
        guard let a = Double(lo.replacingOccurrences(of:",",with:".")),
              let b = Double(hi.replacingOccurrences(of:",",with:".")),
              a.isFinite, b.isFinite, b > a, scale != "log10" || a > 0 else { return nil }
        return [a, b]
    }
    private var rangesValid: Bool {
        (!customXRange || parsed(xLo, xHi, xScale) != nil) &&
        (plotKind == 2 || !customYRange || parsed(yLo, yHi, yScale) != nil)
    }
    private var builtFigure: Figure {
        var next = initial
        next.style = style.isDefault ? nil : style
        if next.map == nil {
            next.xScale = xScale
            next.yScale = yScale
            next.xLimits = customXRange ? parsed(xLo, xHi, xScale) : nil
            next.yLimits = (plotKind != 2 && customYRange) ? parsed(yLo, yHi, yScale) : nil
            if next.overlay == nil {
                next.histogram = plotKind == 2
                next.density = plotKind == 1
                next.dots = dots
            }
        }
        return next
    }

    private func sizeRow(_ title: String, value: Binding<Double?>, defaultValue: Double, range: ClosedRange<Double>) -> some View {
        let current = value.wrappedValue ?? defaultValue
        return HStack {
            Text(title).frame(width:110,alignment:.leading)
            Slider(value:Binding(get:{current},set:{ value.wrappedValue = abs($0 - defaultValue) < 0.05 ? nil : ($0 * 2).rounded() / 2 }),
                   in:range, step:0.5)
            Text(String(format:"%.1f pt",current)).monospacedDigit().frame(width:52,alignment:.trailing)
        }
    }

    private var fontsTab: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Toggle(m.tr("Show title","显示标题"), isOn:Binding(get:{style.showTitle ?? true},set:{style.showTitle = $0 ? nil : false}))
                Spacer()
                Toggle(m.tr("Show subtitle","显示副标题"), isOn:Binding(get:{style.showSubtitle ?? true},set:{style.showSubtitle = $0 ? nil : false}))
            }.toggleStyle(.checkbox)
            HStack {
                Text(m.tr("Custom title","自定义标题")).frame(width:110,alignment:.leading)
                TextField(m.tr("Default sample name","默认样本名"), text:Binding(
                    get:{style.customTitle ?? ""},
                    set:{ let s = $0.trimmingCharacters(in:.whitespacesAndNewlines); style.customTitle = s.isEmpty ? nil : $0 }
                )).textFieldStyle(.roundedBorder)
            }
            Divider()
            sizeRow(m.tr("Title size","标题字号"), value:$style.titleSize, defaultValue:14, range:8...28)
            sizeRow(m.tr("Subtitle size","副标题字号"), value:$style.subtitleSize, defaultValue:11.5, range:7...22)
            sizeRow(m.tr("Axis title","坐标轴标题"), value:$style.axisTitleSize, defaultValue:11, range:7...24)
            sizeRow(m.tr("Tick labels","刻度数字"), value:$style.tickSize, defaultValue:10, range:6...20)
            sizeRow(m.tr("Gate labels","门标签字号"), value:$style.gateLabelSize, defaultValue:10, range:6...22)
            sizeRow(m.tr("Legend","图例字号"), value:$style.legendSize, defaultValue:12, range:7...22)
        }
    }

    private func scalePicker(_ channel: String, selection: Binding<String>, customRange: Binding<Bool>) -> some View {
        let wsp = m.project.wspScale(for:channel)
        return Picker("", selection:Binding(get:{selection.wrappedValue}, set:{
            selection.wrappedValue = $0
            customRange.wrappedValue = false
        })) {
            if let wsp { Text("WSP").tag(wsp) }
            ForEach(["linear","log10","logicle","wide","asinh"],id:\.self) { key in
                Text(m.scaleName(key)).tag(key)
            }
        }.pickerStyle(.segmented).labelsHidden()
    }

    private var axesTab: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Toggle(m.tr("Show tick labels","显示刻度数字"), isOn:Binding(get:{style.showTicks ?? true},set:{style.showTicks = $0 ? nil : false}))
                Spacer()
                Toggle(m.tr("Show grid lines","显示网格线"), isOn:Binding(get:{style.showGrid ?? false},set:{style.showGrid = $0 ? true : nil}))
            }.toggleStyle(.checkbox)
            Divider()
            Text("X · " + m.label(initial.x)).sectionHeading()
            HStack {
                Text(m.tr("Label","轴标题")).frame(width:68,alignment:.leading)
                TextField(m.label(initial.x), text:Binding(
                    get:{style.customXLabel ?? ""},
                    set:{ style.customXLabel = $0.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ? nil : $0 }
                )).textFieldStyle(.roundedBorder)
            }
            if initial.map == nil {
                scalePicker(initial.x, selection:$xScale, customRange:$customXRange)
                HStack {
                    Toggle(m.tr("Custom range","自定义范围"), isOn:$customXRange).toggleStyle(.checkbox)
                    TextField("Min",text:$xLo).textFieldStyle(.roundedBorder).frame(width:95).disabled(!customXRange)
                    Text("–")
                    TextField("Max",text:$xHi).textFieldStyle(.roundedBorder).frame(width:95).disabled(!customXRange)
                }
            }
            if plotKind != 2 {
                Divider()
                Text("Y · " + m.label(initial.y)).sectionHeading()
                HStack {
                    Text(m.tr("Label","轴标题")).frame(width:68,alignment:.leading)
                    TextField(m.label(initial.y), text:Binding(
                        get:{style.customYLabel ?? ""},
                        set:{ style.customYLabel = $0.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ? nil : $0 }
                    )).textFieldStyle(.roundedBorder)
                }
                if initial.map == nil {
                    scalePicker(initial.y, selection:$yScale, customRange:$customYRange)
                    HStack {
                        Toggle(m.tr("Custom range","自定义范围"), isOn:$customYRange).toggleStyle(.checkbox)
                        TextField("Min",text:$yLo).textFieldStyle(.roundedBorder).frame(width:95).disabled(!customYRange)
                        Text("–")
                        TextField("Max",text:$yHi).textFieldStyle(.roundedBorder).frame(width:95).disabled(!customYRange)
                    }
                }
            }
            if !rangesValid {
                Text(m.tr("Check custom min/max. Log requires positive min.","请检查自定义上下限，Log 下限需大于 0。"))
                    .font(.caption).foregroundStyle(.red)
            }
        }
    }

    private var gatesTab: some View {
        VStack(alignment:.leading,spacing:12) {
            Toggle(m.tr("Show gate outlines and labels","显示门轮廓与标签"), isOn:Binding(
                get:{style.showGates ?? true}, set:{style.showGates = $0 ? nil : false}
            )).toggleStyle(.checkbox)
            HStack {
                Text(m.tr("Line width","门线粗细")).frame(width:110,alignment:.leading)
                Slider(value:Binding(get:{style.gateLineWidth ?? 1.3},set:{style.gateLineWidth = ($0*10).rounded()/10}),
                       in:0.5...4.0, step:0.1)
                Text(String(format:"%.1f pt",style.gateLineWidth ?? 1.3)).monospacedDigit().frame(width:52,alignment:.trailing)
            }
            HStack {
                Text(m.tr("Gate color","门线颜色")).frame(width:110,alignment:.leading)
                HStack(spacing:8) {
                    ForEach(gateColors,id:\.1) { _, hex in
                        let selected = (style.gateColor ?? 0x1E2623) == hex
                        Button { style.gateColor = hex == 0x1E2623 ? nil : hex } label: {
                            Circle().fill(Color(plotRGB:hex)).frame(width:20,height:20)
                                .overlay(Circle().stroke(.white,lineWidth:selected ? 2 : 0).padding(2))
                                .overlay(Circle().stroke(selected ? Theme.green : Theme.border,lineWidth:selected ? 2 : 1))
                        }.buttonStyle(.plain)
                    }
                }
            }
            Divider()
            Text(m.tr("Gate label content","门标签内容")).sectionHeading()
            HStack(spacing:18) {
                Toggle(m.tr("Name","名称"), isOn:Binding(get:{style.showGateName ?? true},set:{style.showGateName = $0 ? nil : false}))
                Toggle(m.tr("Percent","百分比"), isOn:Binding(get:{style.showGatePercent ?? true},set:{style.showGatePercent = $0 ? nil : false}))
                Toggle(m.tr("Count","事件数"), isOn:Binding(get:{style.showGateCount ?? false},set:{style.showGateCount = $0 ? true : nil}))
            }.toggleStyle(.checkbox)
            Toggle(m.tr("White label background","门标签白色背景框"), isOn:Binding(
                get:{style.gateLabelOpaque ?? true}, set:{style.gateLabelOpaque = $0 ? nil : false}
            )).toggleStyle(.checkbox)
        }
    }

    private var styleTab: some View {
        VStack(alignment:.leading,spacing:12) {
            if initial.map == nil && initial.overlay == nil {
                HStack {
                    Text(m.tr("Plot type","图形类型")).frame(width:110,alignment:.leading)
                    Picker("",selection:$plotKind) {
                        Text(m.tr("Scatter","散点图")).tag(0)
                        Text(m.tr("Density","密度图")).tag(1)
                        Text(m.tr("Histogram","直方图")).tag(2)
                    }.pickerStyle(.segmented).labelsHidden()
                }
                if plotKind != 2 {
                    HStack {
                        Text(m.tr("Point size","散点大小")).frame(width:110,alignment:.leading)
                        Picker("",selection:$dots) {
                            ForEach([0.65, 1.0, 1.5, 2.0],id:\.self) { v in
                                Text("\(Int((v*100).rounded()))%").tag(v)
                            }
                        }.pickerStyle(.segmented).labelsHidden()
                    }
                }
                Divider()
            }
            Toggle(m.tr("Show plot border","显示图框边框"), isOn:Binding(
                get:{style.showBorder ?? true}, set:{style.showBorder = $0 ? nil : false}
            )).toggleStyle(.checkbox)
            Toggle(m.tr("Show legend","显示图例"), isOn:Binding(
                get:{style.showLegend ?? true}, set:{style.showLegend = $0 ? nil : false}
            )).toggleStyle(.checkbox)
        }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Text(m.tr("Graph Properties","图形属性")).font(.headline)
                Spacer()
                Picker("",selection:$tab) {
                    Text(m.tr("Fonts","字体")).tag(0)
                    Text(m.tr("Axes","坐标轴")).tag(1)
                    Text(m.tr("Gates","门与标注")).tag(2)
                    Text(m.tr("Style","外观")).tag(3)
                }.pickerStyle(.segmented).labelsHidden().frame(width:300)
            }
            Divider()
            ScrollView {
                Group {
                    if tab == 0 { fontsTab }
                    else if tab == 1 { axesTab }
                    else if tab == 2 { gatesTab }
                    else { styleTab }
                }.padding(.vertical,2)
            }.frame(height:290)
            Divider()
            HStack {
                Button(m.tr("Reset defaults","恢复默认")) {
                    style = FigureStyle()
                    customXRange = false; customYRange = false
                }.buttonStyle(.plain).foregroundStyle(Theme.muted)
                Spacer()
                Button(m.tr("Apply to all on page","应用到本页全部")) {
                    m.updateFigure(builtFigure)
                    m.applyStyleToPage(style.isDefault ? nil : style)
                    dismiss()
                }.disabled(!rangesValid)
                Button(m.tr("Cancel","取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(m.tr("Apply","应用")) {
                    m.updateFigure(builtFigure)
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(!rangesValid)
            }
        }.padding(18).frame(width:520).tint(Theme.green)
    }
}
