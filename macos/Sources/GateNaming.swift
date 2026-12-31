import SwiftUI

// A gate name is also its ID in the analysis engine and exported tables.
enum GateName {
    static func key(_ text: String) -> String {
        text.folding(options:.caseInsensitive,locale:nil)
    }
    static func valid(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 48 && !text.contains(where:\.isNewline) &&
        !"=+-@".contains(text.prefix(1)) && !["all","sample_id","row_index"].contains(key(text))
    }

    static func suggestion(_ gate: Gate, channels: [Channel], axes: [Domain], language: InterfaceLanguage) -> String {
        if gate.kind == "membership",gate.embeddingID != nil {return language == .chinese ? "UMAP 选区" : "UMAP selection"}
        let x = channels.first { $0.name == gate.x }, y = channels.first { $0.name == gate.y }
        let zh = language == .chinese
        func label(_ channel: Channel?, _ fallback: String) -> String {
            let marker = channel?.marker.trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
            let value = marker.isEmpty ? fallback : marker
            return value.split(whereSeparator:\.isWhitespace).joined(separator:" ")
        }
        let a = label(x,gate.x), b = label(y,gate.y)
        let range = gate.kind == "rangeX" || gate.kind == "rangeY"
        if !range && gate.kind != "quadrant", let x, let y {
            if Set([x.role,y.role]) == ["fsc","ssc"] {
                return zh ? "细胞" : "Cells"
            }
            if x.role == y.role && ["fsc","ssc"].contains(x.role) {
                let suffixes = Set([gate.x,gate.y].map { $0.uppercased().suffix(1) })
                if suffixes.contains("A") && (suffixes.contains("H") || suffixes.contains("W")) {
                    return zh ? "单细胞" : "Singlets"
                }
            }
        }
        // Only describe a high/low range when the entire shape is on that side
        // of the displayed axis. Plot position alone doesn't define positivity.
        func describe(_ label: String, _ channel: Channel?, _ axis: Int) -> String {
            guard channel?.role == "signal", gate.kind != "quadrant" else { return label }
            let values: [Double]
            if let bounds = gate.bounds {
                values = range ? bounds : Array(bounds.dropFirst(axis*2).prefix(2))
            } else {
                values = (gate.vertices ?? []).map { $0[axis] }
            }
            let middle = axes[axis].value(0.5)
            if let lo = values.min(), lo >= middle { return label + (zh ? " 高" : " high") }
            if let hi = values.max(), hi <= middle { return label + (zh ? " 低" : " low") }
            return label
        }
        if range {
            let horizontal = gate.kind == "rangeX"
            let label = horizontal ? a : b
            let name = describe(label,horizontal ? x : y,horizontal ? 0 : 1)
            return name == label ? label + (zh ? " 区间" : " range") : name
        }
        let left = describe(a,x,0), right = describe(b,y,1)
        return "\(left.prefix(22)) × \(right.prefix(22))"
    }
}

// The sheet edits only the newly appended leaf (or linked quadrant group).
// Region 0 represents the complete set of four quadrants.
final class GateNaming: ObservableObject, Identifiable {
    let id = UUID()
    let gate: Gate
    @Published var counts: [Int]
    var pending: Bool { counts.isEmpty }
    // An early Return closes the editor. Only this creation can consume the name.
    var submission: (name: String, region: Int)?
    var editedName: String?
    var editedRegion: Int?
    let parentCount: Int
    let initialRegion: Int
    private let base: String
    private let used: Set<String>
    var quadrants: Bool { gate.kind == "quadrant" }

    init(_ gate: Gate, counts: [Int], region: Int, frame: Frame, project: Project, language: InterfaceLanguage) {
        self.gate = gate
        self.counts = counts
        parentCount = frame.count
        initialRegion = gate.kind == "quadrant" ? region : 0
        used = Set(project.activeGates.map { GateName.key($0.id) })
        let title = GateName.suggestion(gate,channels:frame.channels,axes:frame.axes,language:language)
        base = GateName.valid(String(title.prefix(48))) ? title : (language == .chinese ? "门" : "Gate")
    }

    func count(_ region: Int) -> Int {
        guard !pending else { return 0 }
        return region == 0 ? counts.reduce(0,+) : counts[region-1]
    }
    func names(_ name: String, region: Int) -> [String] {
        guard quadrants && region == 0 else { return [name] }
        return (1...4).map { (name.isEmpty ? "" : name + " ") + "Q\($0)" }
    }
    func available(_ name: String, region: Int) -> Bool {
        names(name,region:region).allSatisfy { GateName.valid($0) && !used.contains(GateName.key($0)) }
    }
    func suggested(_ region: Int) -> String {
        let limit = quadrants ? 45 : 48
        var n = 1
        while true {
            let suffix = n == 1 ? "" : "-\(n)"
            let prefix = base.prefix(limit-suffix.count).trimmingCharacters(in:.whitespaces)
            let name = prefix + suffix + (region == 0 ? "" : " Q\(region)")
            if available(name,region:region) { return name }
            n += 1
        }
    }
    func gates(_ name: String, region: Int) -> [Gate] {
        names(name,region:region).enumerated().map { index, label in
            var result = gate
            result.id = label
            if quadrants {
                result.region = "Q\(region == 0 ? index+1 : region)"
                result.quadrantGroup = region == 0 ? id : nil
            }
            return result
        }
    }
    var added: [Gate] { gates(suggested(initialRegion),region:initialRegion) }
}

extension Project {
    mutating func appendGates(_ children: [Gate]) {
        guard let first = children.first else {return}
        if focus == first.parent {rememberPlot()}
        beginLocalGateEdit()
        if first.kind != "membership" {
            let plot = GatePlot(self)
            for child in children {activePlots.drawings[child.id] = plot}
        }
        activeGates.append(contentsOf:children)
        focus = children.count == 1 ? first.id : first.parent
        if children.count > 1 { schema = max(schema,3) }
        if isHistogram && first.kind == "rangeX" {
            activeHistograms = (activeHistograms ?? []).union([first.id])
        }
    }
}

struct RegionPicker: View {
    let m: Workspace
    @Binding var region: Int
    var compact = false

    private var picker: some View {
        Picker(m.tr("Quadrants","象限"),selection:$region) {
            Text(m.tr("All four","四象限")).tag(0)
            ForEach(1...4,id:\.self) { i in Text("Q\(i)").tag(i) }
        }.labelsHidden()
    }
    var body: some View {
        if compact { picker.pickerStyle(.menu) }
        else { picker.pickerStyle(.segmented) }
    }
}

struct GateNamingEditor: View {
    @ObservedObject var m: Workspace
    @ObservedObject var request: GateNaming
    @State private var region: Int
    @State private var name: String
    @FocusState private var focused: Bool

    init(m: Workspace, request: GateNaming) {
        self.m = m
        self.request = request
        _region = State(initialValue:request.initialRegion)
        _name = State(initialValue:request.suggested(request.initialRegion))
    }

    private var group: Bool { request.quadrants && region == 0 }
    private var trimmed: String { name.trimmingCharacters(in:.whitespacesAndNewlines) }
    private var issue: String? {
        if !request.pending && request.count(region) == 0 { return m.tr("This quadrant is empty.","此象限内没有事件。") }
        let limit = group ? 45 : 48
        if trimmed.count > limit { return m.tr("Use up to \(limit) characters.","最多可输入 \(limit) 个字符。") }
        if trimmed.isEmpty && !group { return m.tr("Enter a gate name.","请输入门名。") }
        if trimmed.contains(where:\.isNewline) || (!trimmed.isEmpty && "=+-@".contains(trimmed.prefix(1))) {
            return m.tr("Use one line and don’t start with =, +, − or @.","请使用单行名称，开头不能是 =、+、- 或 @。")
        }
        if !request.available(trimmed,region:region) {
            return m.tr("This name is in use or reserved.","该名称已被使用或为系统保留名称。")
        }
        return nil
    }
    private func done() {
        guard issue == nil else {return}
        m.finishNaming(request,name:trimmed,region:region)
    }
    var body: some View {
        let count = request.count(region)
        let share = percent(Double(count)*100 / Double(max(1,request.parentCount)))
        VStack(alignment:.leading,spacing:14) {
            HStack(spacing:8) {
                Image(systemName:request.pending ? "pencil.circle.fill" : "checkmark.circle.fill").foregroundStyle(Theme.green)
                Text(request.quadrants ? m.tr("Name quadrants","象限命名") : m.tr("Name gate","子门命名"))
                Spacer()
                Text(request.gate.kind == "membership" ? m.tr("Mapped events · This tube","有坐标的事件 · 仅本管") : m.tr("This tube only","仅当前管")).supporting()
            }.font(.system(size:16,weight:.semibold))
            if request.quadrants {
                RegionPicker(m:m,region:$region)
                    .onChange(of:region) { old,new in
                        if trimmed == request.suggested(old) { name = request.suggested(new) }
                    }
            }
            VStack(alignment:.leading,spacing:7) {
                HStack {
                    Text(group ? m.tr("Name prefix","名称前缀") : m.tr("Gate name","门名")).fontWeight(.medium)
                    Spacer()
                    Text(request.pending ? m.tr("Counting events…","正在统计事件…") : m.tr("\(count.formatted()) events · \(share) of parent","\(count.formatted()) 个事件 · 占父门 \(share)"))
                        .supporting().monospacedDigit()
                }
                TextField(group ? m.tr("Optional prefix","可选前缀") : request.suggested(region),text:$name)
                    .textFieldStyle(.roundedBorder).controlSize(.large).focused($focused).onSubmit(done)
                if let issue {
                    Text(issue).foregroundStyle(.red).font(.system(size:12))
                } else if group {
                    HStack(spacing:0) {
                        ForEach(1...4,id:\.self) { i in
                            let pct = percent(Double(request.count(i))*100 / Double(max(1,request.parentCount)))
                            Text(request.pending ? "Q\(i)  —" : "Q\(i)  \(pct)").frame(maxWidth:.infinity)
                        }
                    }.supporting().monospacedDigit()
                }
            }
            HStack(spacing:8) {
                Spacer()
                Button(m.tr("Keep default","保留默认名称")) { m.keepGateName(request) }
                    .buttonStyle(ActionStyle(plain:true)).keyboardShortcut(.cancelAction)
                Button(m.tr("Done","完成"),action:done).buttonStyle(ActionStyle(primary:true))
                    .keyboardShortcut(.defaultAction).disabled(issue != nil)
            }
        }.font(.system(size:13)).foregroundStyle(Theme.ink).padding(22).frame(width:396)
            .background { RoundedRectangle(cornerRadius:14).fill(Theme.surface)
                .shadow(color:.black.opacity(0.16),radius:15,y:5) }
            .overlay(RoundedRectangle(cornerRadius:14).stroke(Theme.border))
            .tint(Theme.green)
            .onAppear { focused = true }
            .onChange(of:name) { _,_ in request.editedName = trimmed }
            .onChange(of:region) { _,value in request.editedRegion = value }
    }
}
