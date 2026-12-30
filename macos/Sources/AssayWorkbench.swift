import SwiftUI
import UniformTypeIdentifiers

private extension Channel {
    var assayUnit: String { if let unit, !unit.isEmpty { return unit }; return "a.u." }
}

private enum AssayKind: String, Encodable, CaseIterable {
    case boolean, mfi, positive, absolute, apoptosis

    func title(_ m: Workspace) -> String {
        switch self {
        case .boolean: return m.tr("Boolean gates","布尔组合")
        case .mfi: return m.tr("ΔMFI & ratio","ΔMFI 与比值")
        case .positive: return m.tr("Positivity","阳性率")
        case .absolute: return m.tr("Absolute counts","绝对计数")
        case .apoptosis: return m.tr("Apoptosis","凋亡四象限")
        }
    }
}

private struct AssayInput: Encodable, Equatable {
    var kind: AssayKind
    var method: String
    var indices: [Int]
    var parent: String
    var gates = [String]()
    var features = [String]()
    var reference: Int?
    var percentile, volume, dilution, beadsAdded: Double?
    var cuts: [Double]?

    var columns: [String] {
        switch kind {
        case .mfi: return ["parent_n","reference_n","mfi","reference_mfi","delta_mfi","ratio"]
        case .positive: return ["parent_n","reference_n","threshold","count","pct_parent"]
        case .absolute: return ["parent_n"] + (method == "beads" ? ["bead_n"] : []) + ["events_per_uL"]
        default: return ["parent_n","count","pct_parent"]
        }
    }
}

private struct AssayOutput: Decodable {
    struct Row: Decodable {
        let index: Int
        let item, status: String
        let missing: [String]
        let values: [String:Double]
    }
    let rows: [Row]
}

private struct AssayRun {
    let input: AssayInput
    let output: AssayOutput
    let source: Project
    let units: [String:String]

    func csv(_ samples: [Sample]) -> Data {
        let o = input
        func quote(_ value: String) -> String {
            "\"" + spreadsheetLabel(value).replacingOccurrences(of:"\"",with:"\"\"") + "\""
        }
        func number(_ value: Double?) -> String { value.map { String($0) } ?? "" }
        func sample(_ i: Int) -> [String] {
            [quote(samples[i].file), "s_" + samples[i].sha.prefix(20)]
        }
        let gates = o.kind == .apoptosis && o.method == "gates" ? ["A-D-","A+D-","A+D+","A-D+"] :
            o.gates.indices.map { "gate_\($0+1)" }
        var headers = ["sample","sample_id","strategy","mode","assay","method","population"] + gates
        var params = [o.kind.rawValue,o.method,quote(o.parent)] + o.gates.map(quote)
        if let ref = o.reference {
            headers += ["control","control_id"]
            params += sample(ref)
        }
        if let p = o.percentile {
            headers += ["control_percentile","positive_if"]
            params += [number(p),"above_threshold"]
        }
        if let cuts = o.cuts {
            headers += ["annexin_channel","dye_channel","annexin_unit","dye_unit","annexin_cut","dye_cut","positive_if"]
            params += o.features.map(quote) + o.features.map { quote(units[$0] ?? "a.u.") }
            params += cuts.map { number($0) } + ["at_or_above_cut"]
        }
        if let volume = o.volume {
            headers += [o.method == "beads" ? "sample_uL" : "acquired_uL","dilution_factor"]
            params += [number(volume),number(o.dilution)]
        }
        if let added = o.beadsAdded {
            headers.append("beads_added")
            params.append(number(added))
        }
        headers += o.reference != nil ? ["channel","signal_unit"] : ["item"]
        headers += ["status","missing_gates"] + o.columns
        var data = Data((headers.joined(separator:",") + "\n").utf8)
        let metadata = params.joined(separator:",")
        for row in output.rows {
            let scope = source.strategy(row.index) == nil ? "shared" : "independent"
            var cells = sample(row.index) + [scope, quote(source.mode), metadata]
            // A leading sign has spreadsheet semantics. Prefix patterns explicitly.
            let item = o.method == "patterns" && row.status != "missing" ? "pattern " + row.item : row.item
            cells.append(quote(item))
            if o.reference != nil { cells.append(quote(units[row.item] ?? "a.u.")) }
            cells += [row.status,quote(row.missing.joined(separator:" | "))]
            cells += o.columns.map { number(row.values[$0]) }
            data.append(contentsOf:cells.joined(separator:",").utf8)
            data.append(10)
        }
        return data
    }
}

private struct AssaySettings {
    var kind = AssayKind.boolean
    var parent = "All"
    var samples = Set<Int>()
    var operation = "patterns"
    var operands = [String]()
    var reference = -1
    var features = Set<String>()
    var statistic = "median"
    var percentile = "99"
    var counting = "volume"
    var beadGate = ""
    var volume = "", sampleVolume = "", dilution = "1", beadsAdded = ""
    var quadrants = "gates"
    var assignments = Array(repeating:"",count:4)
    var annexin = "", dye = "", aCut = "", dCut = ""

    func input(_ frame: Frame, gates: [String]) -> AssayInput? {
        guard !frame.hasPendingSamples, !samples.isEmpty, samples.isSubset(of:frame.samples.indices),
              gates.contains(parent) else { return nil }
        var o = AssayInput(kind:kind,method:"",indices:samples.sorted(),parent:parent)
        let signals = frame.channels.filter { $0.role == "signal" }.map(\.name)
        func number(_ s: String) -> Double? {
            guard let value = Double(s.trimmingCharacters(in:.whitespaces)), value.isFinite else {return nil}
            return value
        }
        switch kind {
        case .boolean:
            let n = operands.count
            guard operation == "NOT" ? n == 1 : n >= (operation == "patterns" ? 1 : 2) && n <= 8 else {return nil}
            o.method = operation
            o.gates = operands
        case .mfi, .positive:
            guard frame.samples.indices.contains(reference), !features.isEmpty, features.isSubset(of:signals) else {return nil}
            o.features = signals.filter(features.contains)
            o.reference = reference
            o.method = kind == .mfi ? statistic : "percentile"
            if kind == .positive {
                guard let p = number(percentile), (0...100).contains(p) else {return nil}
                o.percentile = p
            }
        case .absolute:
            guard let v = number(counting == "volume" ? volume : sampleVolume), v > 0,
                  let d = number(dilution), d > 0 else {return nil}
            o.method = counting
            o.volume = v
            o.dilution = d
            if counting == "beads" {
                guard let b = number(beadsAdded), b > 0 else {return nil}
                o.gates = [beadGate]
                o.beadsAdded = b
            }
        case .apoptosis:
            o.method = quadrants
            if quadrants == "gates" {
                o.gates = assignments
            } else {
                guard annexin != dye, signals.contains(annexin), signals.contains(dye),
                      let a = number(aCut), let d = number(dCut) else {return nil}
                o.features = [annexin,dye]
                o.cuts = [a,d]
            }
        }
        guard Set(o.gates).count == o.gates.count,
              o.gates.allSatisfy({$0 != "All" && $0 != parent && gates.contains($0)}) else {return nil}
        return o
    }
}

struct AssayWorkbench: View {
    @ObservedObject var m: Workspace
    let frame: Frame
    @State private var settings = AssaySettings()
    @State private var completed: AssayRun?
    @State private var search = ""
    @State private var gates = [String]()

    private var targets: [String] { gates.filter { $0 != "All" && $0 != settings.parent } }
    private var signals: [Channel] { frame.channels.filter { $0.role == "signal" } }
    private var input: AssayInput? { settings.input(frame,gates:gates) }
    private var current: AssayRun? {
        guard let result = completed, result.input == input,
              result.source.scales == m.project.scales, result.source.sameGateInputs(m.project) else {return nil}
        return result
    }
    private func reset() {
        var seen = Set<String>()
        gates = frame.samples.flatMap(\.stats).map(\.id).filter { seen.insert($0).inserted }
        settings = AssaySettings()
        settings.parent = m.project.focus
        settings.samples = Set(frame.samples.indices)
        completed = nil
        search = ""
    }
    private func run() {
        guard let request = input else {return}
        let source = m.project
        completed = nil
        m.runTool("assay", request) { (result:AssayOutput) in
            guard request == input, result.rows.allSatisfy({ frame.samples.indices.contains($0.index) }) else {return}
            let units = Dictionary(uniqueKeysWithValues:signals.map { ($0.name,$0.assayUnit) })
            completed = AssayRun(input:request,output:result,source:source,units:units)
        }
    }
    @MainActor private func export() {
        guard let result = current, m.busy == nil else {return}
        let dialog = NSSavePanel()
        dialog.allowedContentTypes = [.commaSeparatedText]
        dialog.nameFieldStringValue = "CytoRhytm-\(result.input.kind.rawValue).csv"
        guard dialog.runModal() == .OK, let url = dialog.url, current != nil else {return}
        let samples = frame.samples
        m.calculate(.export(UUID()),m.tr("Exporting CSV","正在导出 CSV")) { _,_ in
            try result.csv(samples).write(to:url,options:.atomic)
        } apply: { _ in
            m.exportURL = url
            m.note = m.tr("CSV saved","CSV 已保存")
        }
    }

    var body: some View {
        VStack(spacing:0) {
            HStack(spacing:18) {
                Picker(m.tr("Assay","分析"),selection:$settings.kind) {
                    ForEach(AssayKind.allCases,id:\.self) { kind in Text(kind.title(m)).tag(kind) }
                }.labelsHidden().pickerStyle(.segmented).frame(maxWidth:670)
                Spacer()
                Button { export() } label: { Label(m.tr("Export CSV","导出 CSV"),systemImage:"square.and.arrow.up") }
                    .buttonStyle(ActionStyle()).disabled(current == nil || m.busy != nil)
            }.padding(.horizontal,18).frame(height:Theme.bar)
            Divider()
            HStack(spacing:0) {
                setup
                results.canvasPane()
            }
        }.tint(Theme.green)
        .onAppear { if gates.isEmpty {reset()} }
        .onChange(of:m.project.fingerprints) { _,_ in reset() }
        .onChange(of:m.analysisExportRequest) { if m.panel == .assay { export() } }
        .onChange(of:settings.parent) { _,id in
            settings.operands.removeAll { $0 == id }
            if settings.beadGate == id {settings.beadGate = ""}
            settings.assignments = settings.assignments.map { $0 == id ? "" : $0 }
        }
    }

    private var setup: some View {
        VStack(alignment:.leading,spacing:12) {
            Text(settings.kind == .absolute ? m.tr("Target population","目标群体") : m.tr("Parent population","父群体")).sectionHeading()
            gatePicker($settings.parent,gates)
            Divider()
            ScrollView {
                LazyVStack(alignment:.leading,spacing:10) {
                    switch settings.kind {
                    case .boolean: boolean
                    case .mfi, .positive: comparison
                    case .absolute: absolute
                    case .apoptosis: apoptosis
                    }
                    Divider().padding(.vertical,3)
                    sampleSelection
                }.toggleStyle(.checkbox).padding(.horizontal,2)
            }.id(settings.kind)
            Button { run() } label: {
                Text(m.tr("Calculate","计算")).frame(maxWidth:.infinity)
            }.buttonStyle(ActionStyle(primary:true)).disabled(input == nil || m.busy != nil)
        }.padding(18).workbenchRail().disabled(frame.hasPendingSamples)
    }

    private func gatePicker(_ value: Binding<String>, _ names: [String]) -> some View {
        Picker(m.tr("Gate","门"),selection:value) {
            if !names.contains(value.wrappedValue) {
                Text(value.wrappedValue.isEmpty ? m.tr("Choose a gate","选择门") :
                     m.tr("Missing · ","缺失 · ") + value.wrappedValue).tag(value.wrappedValue)
            }
            ForEach(names,id:\.self) { id in Text(m.gateLabel(id)).tag(id) }
        }.labelsHidden().help(m.gateLabel(value.wrappedValue))
    }
    private func toggle<T:Hashable>(_ key:T, _ values:Binding<Set<T>>) -> Binding<Bool> {
        Binding(get:{ values.wrappedValue.contains(key) },set:{ selected in
            if selected {values.wrappedValue.insert(key)} else {values.wrappedValue.remove(key)}
        })
    }
    private func numberField(_ title:String, _ text:Binding<String>) -> some View {
        HStack {
            Text(title)
            Spacer()
            TextField("—",text:text).frame(width:76).multilineTextAlignment(.trailing)
                .accessibilityLabel(title)
        }
    }
    @ViewBuilder private var sampleSelection: some View {
        HStack {
            Text(m.tr("Samples","样本")).sectionHeading()
            Text("\(settings.samples.count)/\(frame.samples.count)").supporting()
            Spacer()
            Button(m.tr("All","全选")) { settings.samples = Set(frame.samples.indices) }
            Button(m.tr("Clear","清空")) { settings.samples = [] }
        }.buttonStyle(.plain).foregroundStyle(Theme.green)
        if frame.samples.count > 8 {
            SearchField(placeholder:m.tr("Find samples","查找样本"),text:$search)
        }
        ForEach(frame.samples.indices.filter { search.isEmpty || frame.samples[$0].file.localizedCaseInsensitiveContains(search) },id:\.self) { i in
            Toggle(frame.samples[i].label,isOn:toggle(i,$settings.samples))
                .lineLimit(1).truncationMode(.middle).help(frame.samples[i].file)
        }
    }

    @ViewBuilder private var boolean: some View {
        LazyVGrid(columns:[GridItem(.flexible()),GridItem(.flexible()),GridItem(.flexible())],spacing:5) {
            ForEach(["patterns","AND","OR","NOT","XOR"],id:\.self) { op in
                let selected = settings.operation == op
                Button {
                    settings.operation = op
                    if op == "NOT" && settings.operands.count > 1 { settings.operands = [] }
                } label: {
                    Text(op == "patterns" ? m.tr("Patterns","全组合") : op)
                        .font(.system(size:12,weight:.medium)).frame(maxWidth:.infinity,minHeight:26)
                        .foregroundStyle(selected ? Theme.green : Theme.ink)
                        .background(selected ? Theme.pale : Theme.surface,in:RoundedRectangle(cornerRadius:6))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        HStack {
            Text(m.tr("Positive gates","阳性门")).sectionHeading()
            Spacer()
            Button(m.tr("Clear","清空")) {settings.operands = []}.buttonStyle(.plain).foregroundStyle(Theme.green)
        }
        ForEach(targets,id:\.self) { name in
            let position = settings.operands.firstIndex(of:name)
            Toggle(isOn:Binding(get:{position != nil},set:{on in
                if on {
                    if settings.operation == "NOT" {settings.operands = [name]}
                    else {settings.operands.append(name)}
                } else {settings.operands.removeAll { $0 == name }}
            })) {
                Text(name).lineLimit(1).truncationMode(.middle)
                Spacer()
                if let position {Text("\(position+1)").supporting()}
            }.disabled(position == nil && settings.operands.count >= 8 && settings.operation != "NOT").help(name)
        }
    }

    @ViewBuilder private var comparison: some View {
        Text(m.tr("Control sample","对照样本")).sectionHeading()
        Picker(m.tr("Control","对照"),selection:$settings.reference) {
            Text(m.tr("Choose a control","选择对照")).tag(-1)
            ForEach(frame.samples.indices,id:\.self) { i in Text(frame.samples[i].file).tag(i) }
        }.labelsHidden()
        if settings.kind == .mfi {
            Picker("MFI",selection:$settings.statistic) {
                Text(m.tr("Median","中位数")).tag("median")
                Text(m.tr("Mean","算术均值")).tag("mean")
            }.pickerStyle(.segmented).labelsHidden()
        } else {
            numberField(m.tr("Percentile (0–100)","百分位 (0–100)"),$settings.percentile)
        }
        HStack {
            Text(m.tr("Signals","信号通道")).sectionHeading()
            Spacer()
            Button(m.tr("All","全选")) {settings.features = Set(signals.map(\.name))}
            Button(m.tr("Clear","清空")) {settings.features = []}
        }.buttonStyle(.plain).foregroundStyle(Theme.green)
        ForEach(signals) { channel in
            Toggle(channel.label,isOn:toggle(channel.name,$settings.features))
                .lineLimit(1).truncationMode(.middle).help(channel.label)
        }
    }

    @ViewBuilder private var absolute: some View {
        Picker(m.tr("Method","方法"),selection:$settings.counting) {
            Text(m.tr("Volume","体积法")).tag("volume")
            Text(m.tr("Beads","微球法")).tag("beads")
        }.pickerStyle(.segmented).labelsHidden()
        if settings.counting == "volume" {
            numberField(m.tr("Acquired µL","采集体积 µL"),$settings.volume)
        } else {
            Text(m.tr("Bead gate","微球门")).sectionHeading()
            gatePicker($settings.beadGate,targets)
            numberField(m.tr("Beads added","加入微球总数"),$settings.beadsAdded)
            numberField(m.tr("Sample µL","样本体积 µL"),$settings.sampleVolume)
        }
        numberField(m.tr("Dilution factor","稀释倍数"),$settings.dilution)
        Text(m.tr("Use the same inputs for all selected samples. Enter 1 for undiluted samples.",
                  "参数适用于所有选中样本。未稀释时填 1。")).supporting()
    }

    private func channelPicker(_ title:String, _ value:Binding<String>, _ cut:Binding<String>) -> some View {
        VStack(alignment:.leading,spacing:7) {
            Text(title).sectionHeading()
            Picker(title,selection:value) {
                Text(m.tr("Choose a signal","选择信号通道")).tag("")
                ForEach(signals) { ch in Text(ch.label).tag(ch.name) }
            }.labelsHidden()
            let unit = signals.first { $0.name == value.wrappedValue }?.assayUnit ?? "a.u."
            numberField(m.tr("Cutoff","阈值") + " (\(unit))",cut)
        }
    }

    // A linked native quadrant has Q4 --, Q3 +-, Q2 ++ and Q1 -+ when
    // Annexin is X. The four assignments remain editable for swapped axes.
    private var linkedGroups: [[Gate]] {
        let children = m.project.activeGates.filter { $0.parent == settings.parent && $0.quadrantGroup != nil }
        var seen = Set<UUID>()
        let groups = Dictionary(grouping:children,by:\.quadrantGroup)
        return children.compactMap { child in
            guard let id = child.quadrantGroup, seen.insert(id).inserted, let group = groups[id] else {return nil}
            let ordered = ["Q4","Q3","Q2","Q1"].compactMap { q in group.first { $0.region == q } }
            return ordered.count == 4 ? ordered : nil
        }
    }
    private var quadrantLabels: [String] { ["A− D−","A+ D−","A+ D+","A− D+"] }
    @ViewBuilder private var apoptosis: some View {
        Picker(m.tr("Quadrants","四象限"),selection:$settings.quadrants) {
            Text(m.tr("Existing gates","已有门")).tag("gates")
            Text(m.tr("Cutoffs","通道阈值")).tag("cuts")
        }.pickerStyle(.segmented).labelsHidden()
        if settings.quadrants == "gates" {
            Text(m.tr("A = Annexin V   D = dead cell dye","A = Annexin V　D = 死细胞染料")).supporting()
            ForEach(linkedGroups,id:\.first?.id) { group in
                Button {
                    settings.assignments = group.map(\.id)
                } label: {
                    Text(m.tr("Use ","套用 ") + group[0].x + " (A) × " + group[0].y + " (D) · " + group[0].id)
                        .lineLimit(2).multilineTextAlignment(.leading)
                }.buttonStyle(.plain).foregroundStyle(Theme.green)
            }
            ForEach(0..<4,id:\.self) { i in
                HStack {
                    Text(quadrantLabels[i]).font(.system(.body,design:.monospaced))
                    gatePicker($settings.assignments[i],targets)
                }
            }
        } else {
            channelPicker("Annexin V",$settings.annexin,$settings.aCut)
            channelPicker(m.tr("Dead cell dye","死细胞染料"),$settings.dye,$settings.dCut)
        }
    }

    private var explanation: String {
        switch settings.kind {
        case .boolean:
            let how: String
            switch settings.operation {
            case "AND": how = m.tr("Inside all selected gates.","同时落入所有已选门。")
            case "OR": how = m.tr("Inside at least one selected gate.","落入至少一个已选门。")
            case "XOR": how = m.tr("Inside an odd number of selected gates.","落入奇数个已选门。")
            case "NOT": how = m.tr("Outside one selected gate.","不落入指定的一个门。")
            default: how = m.tr("Each sign follows the selection order. + inside, − outside.","按勾选顺序显示所有组合，+ 表示门内，− 表示门外。")
            }
            return how + m.tr(" Each percentage uses the selected parent as denominator."," 各项比例均以所选父群体为分母。")
        case .mfi:
            return m.tr("MFI uses linear signal units. ΔMFI = sample − control. Ratio = sample / control, undefined at zero control.",
                        "使用线性信号强度。ΔMFI = 样本 − 对照，比值 = 样本 / 对照，对照为零时比值留空。")
        case .positive:
            return m.tr("Positive events exceed the control percentile in the same channel and parent. Divide by sample parent count.",
                        "按同一父群体、同一通道的对照百分位取阈值。阳性率 = 严格高于阈值的事件数 / 样本父群体事件数。")
        case .absolute:
            return settings.counting == "volume" ?
                m.tr("Target events × dilution / acquired µL. Use the volume corresponding to retained events after cleaning.",
                     "目标事件数 × 稀释倍数 / 采集体积 (µL)。清洗后请填写与保留事件对应的采集体积。") :
                m.tr("Target / bead events × beads added × dilution / sample µL before adding beads. Keep the two gates separate.",
                     "目标事件数 / 微球事件数 × 加入微球总数 × 稀释倍数 / 加球前样本体积 (µL)。目标与微球门须互斥。")
        case .apoptosis:
            let rule = settings.quadrants == "gates" ?
                m.tr("Four disjoint gates must cover the parent.","四个门须互斥且完整覆盖父群体。") :
                m.tr("Positive at or above each cutoff in linear units.","线性信号达到或超过阈值判为阳性。")
            return rule + m.tr(" Annexin V+ includes both dye states. Double positivity can include late apoptosis or necrosis.",
                               " Annexin V+ 合计包含两种染料状态。双阳性可见于晚期凋亡或坏死。")
        }
    }

    private var prompt: String {
        if frame.samples.isEmpty {return m.tr("Import samples first","请先导入样本")}
        if frame.hasPendingSamples {return m.tr("Updating gate counts…","正在更新门计数…")}
        if settings.samples.isEmpty {return m.tr("Select samples to analyze","请选择待分析样本")}
        if input != nil {
            return completed == nil ? m.tr("Ready to calculate","设置完成，点击计算") :
                m.tr("Settings changed. Calculate again.","设置已更改，请重新计算。")
        }
        switch settings.kind {
        case .boolean:
            if targets.isEmpty {return m.tr("Create gates or choose another parent.","请先创建门或更换父群体。")}
            if settings.operation == "NOT" {return m.tr("Choose one gate","请选择一个门")}
            return settings.operation == "patterns" ? m.tr("Choose 1–8 gates","请选择 1–8 个门") : m.tr("Choose 2–8 gates","请选择 2–8 个门")
        case .mfi, .positive:
            if signals.isEmpty { return m.tr("No signal channels available","没有可用信号通道") }
            return settings.kind == .mfi ? m.tr("Choose a control and signals","请选择对照样本和信号通道") :
                m.tr("Choose a control, signals and a valid percentile","请选择对照、信号通道和有效百分位")
        case .absolute:
            return settings.counting == "volume" ? m.tr("Enter a positive volume and dilution factor","请输入正的体积和稀释倍数") :
                m.tr("Choose a separate bead gate and enter positive values","请选择独立的微球门，输入正数参数")
        case .apoptosis:
            return settings.quadrants == "gates" ? m.tr("Assign four distinct gates or switch to cutoffs","请指定四个不同的门，或切换到通道阈值") :
                m.tr("Choose two different channels and set cutoffs","请选择两个不同的通道并填写阈值")
        }
    }

    @ViewBuilder private var results: some View {
        VStack(alignment:.leading,spacing:10) {
            VStack(alignment:.leading,spacing:7) {
                Text(settings.kind.title(m) + "  ·  " + m.gateLabel(settings.parent)).sectionHeading()
                Text(explanation).supporting().fixedSize(horizontal:false,vertical:true)
                if settings.kind == .boolean && !settings.operands.isEmpty {
                    let order = settings.operands.enumerated().map { "\($0.offset+1)  \($0.element)" }.joined(separator:"    ")
                    Text(order).foregroundStyle(Theme.green).lineLimit(2).help(order)
                }
            }.padding([.horizontal,.top],18)
            if let result = current, !result.output.rows.isEmpty {
                AssayTable(m:m, samples:frame.samples, result:result)
            } else {
                Divider()
                VStack(spacing:12) {
                    Image(systemName:"tablecells").font(.system(size:30)).foregroundStyle(Theme.green)
                    Text(prompt).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            }
        }
    }
}

private struct AssayTable: View {
    let m: Workspace
    let samples: [Sample]
    let result: AssayRun

    private var columns: [String] {result.input.columns}
    private func title(_ key:String) -> String {
        switch key {
        case "parent_n": return result.input.kind == .absolute ? m.tr("Target n","目标数") : m.tr("Parent n","父群数")
        case "count": return result.input.kind == .positive ? m.tr("Positive","阳性数") : m.tr("Count","事件数")
        case "pct_parent": return m.tr("% Parent","占父群 %")
        case "reference_n": return m.tr("Ctrl n","对照数")
        case "threshold": return m.tr("Cutoff","阈值")
        case "mfi": return "MFI"
        case "reference_mfi": return m.tr("Ctrl MFI","对照 MFI")
        case "delta_mfi": return "ΔMFI"
        case "ratio": return m.tr("Ratio","比值")
        case "bead_n": return m.tr("Bead n","微球数")
        case "events_per_uL": return m.tr("Events/µL","事件/µL")
        default: return key
        }
    }
    private func status(_ row:AssayOutput.Row) -> String {
        switch row.status {
        case "missing": return m.tr("Missing gates · ","缺门 · ") + row.missing.joined(separator:", ")
        case "empty": return m.tr("Empty population","群体为空")
        case "missingControl": return m.tr("Control lacks the parent gate","对照缺少父门")
        case "emptyControl": return m.tr("Empty control population","对照群体为空")
        case "zeroControl": return m.tr("Control MFI is zero","对照 MFI 为零")
        case "overlap": return m.tr("Target and bead gates overlap","目标与微球门有重叠")
        case "noBeads": return m.tr("No bead events","微球事件数为零")
        case "partition": return m.tr("Quadrants overlap, extend outside or leave gaps in the parent","四象限存在重叠、越界或遗漏")
        default: return row.status
        }
    }
    private func item(_ row:AssayOutput.Row) -> String {
        switch result.input.kind {
        case .absolute: return result.input.method == "volume" ? m.tr("Volume","体积法") : m.tr("Beads","微球法")
        case .apoptosis:
            switch row.item {
            case "A-D-": return m.tr("−/−  Viable","−/−  存活")
            case "A+D-": return m.tr("+/−  Early apoptotic","+/−  早期凋亡")
            case "A+D+": return m.tr("+/+  Double positive","+/+  双阳性")
            case "A-D+": return m.tr("−/+  Dye only","−/+  染料单阳")
            case "Annexin V+": return m.tr("Annexin V+ total","Annexin V+ 合计")
            default: return "—"
            }
        case .boolean: return row.item == "patterns" ? "—" : row.item.replacingOccurrences(of:"-",with:"−")
        default: return row.item + " (" + (result.units[row.item] ?? "a.u.") + ")"
        }
    }
    private func formatted(_ value: Double?, _ key:String) -> String {
        guard let value else {return "—"}
        if key == "pct_parent" { return percent(value) }
        if key.hasSuffix("_n") || key == "count" {return String(format:"%.0f",value)}
        return String(format:"%.6g",value)
    }
    private func line(_ row: AssayOutput.Row?) -> some View {
        let file = row.map {samples[$0.index].file} ?? m.tr("Sample","样本")
        let label = row.map(item) ?? (result.input.reference == nil ? m.tr("Item","项目") : m.tr("Channel","通道"))
        return HStack(spacing:6) {
            Text(file).truncationMode(.middle).frame(maxWidth:.infinity,alignment:.leading).help(file)
            Text(label).truncationMode(.middle).frame(maxWidth:.infinity,alignment:.leading).help(label)
                .monospaced(result.input.method == "patterns")
            ForEach(columns,id:\.self) { key in
                let value = row?.values[key]
                let text = row == nil ? title(key) : formatted(value,key)
                Text(text).monospacedDigit().minimumScaleFactor(0.8)
                    .frame(width:columns.count == 6 ? 74 : columns.count == 5 ? 88 : 110,alignment:.trailing)
                    .help(value.map { String($0) } ?? text)
            }
        }.lineLimit(1).frame(height:32).padding(.horizontal,16)
    }
    var body: some View {
        let rows = result.output.rows
        VStack(spacing:0) {
            line(nil).fontWeight(.medium).foregroundStyle(Theme.muted).background(Theme.background)
            ScrollView {
                LazyVStack(spacing:0) {
                    ForEach(rows.indices,id:\.self) { i in
                        let row = rows[i]
                        VStack(alignment:.leading,spacing:0) {
                            line(row)
                            if row.status != "ok" {
                                Text(status(row)).foregroundStyle(.secondary)
                                    .padding(.horizontal,16).padding(.bottom,7)
                            }
                            Divider()
                        }.background(row.item == "Annexin V+" && result.input.kind == .apoptosis ? Theme.pale : Theme.surface)
                    }
                }
            }
        }.font(.system(size:12)).foregroundStyle(Theme.ink).textSelection(.enabled)
    }
}
