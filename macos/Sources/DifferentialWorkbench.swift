import SwiftUI
import UniformTypeIdentifiers

private struct DifferentialTube: Encodable, Equatable, Identifiable {
    let index: Int, sha: String, sizes: [Int]
    var arm: Int, replicate: String
    var id: Int { index }
    var count: Int { sizes.reduce(0,+) }
    var key: String { replicate.trimmingCharacters(in:.whitespacesAndNewlines).lowercased() }
}

private struct DifferentialInput: Encodable, Equatable {
    let k: Int, parent: String, markers: [String], adjusted: Bool, residual: Adjustment?
    var tubes: [DifferentialTube]
    var confirmed = false
    var minimum = 20

    init(_ run: ClusterRun, _ doc: Project) {
        k = run.options.k
        parent = run.options.parent
        markers = run.options.markers ?? run.options.features
        residual = run.residual
        adjusted = run.residual != nil
        let groups = doc.groupNames
        let names = Set(run.options.indices.map { groups[$0] }.filter { !$0.isEmpty }).sorted()
        tubes = run.result.rows.map { row in
            let sha = doc.fingerprints[row.index]
            let slot = names.firstIndex(of:groups[row.index])
            return DifferentialTube(index:row.index,sha:sha,sizes:row.sizes ?? [],
                                    arm:names.count == 2 ? (slot.map { $0+1 } ?? 0) : 0,
                                    replicate:doc.biologicalIDs?[sha] ?? "")
        }
    }
    var included: [DifferentialTube] { tubes.filter { $0.arm != 0 } }
    var conflicts: Set<String> {
        let ids = Dictionary(grouping:included,by:\.key)
        return Set(ids.keys.filter { $0.isEmpty || ids[$0]!.count > 1 })
    }
}

private struct DifferentialRow: Decodable, Identifiable {
    let cluster, nA, nB, low, missing: Int
    let marker, issue: String?
    let meanA, meanB, effect, p, q: Double?
    let values: [Double?], states: [String]
    var id: String { "\(cluster):" + (marker ?? "") }
}

private struct DifferentialResult: Decodable {
    let rows: [DifferentialRow], indices: [Int], tested: Int
    func matches(_ input: DifferentialInput) -> Bool {
        let width = input.markers.count + 1
        guard indices == input.included.map(\.index), rows.count == input.k * width else {return false}
        return rows.enumerated().allSatisfy { i,row in
            row.cluster == i / width && row.marker == (i % width == 0 ? nil : input.markers[i % width - 1])
            && row.values.count == indices.count && row.states.count == indices.count
        }
    }
}

struct DifferentialWorkbench: View {
    @ObservedObject var m: Workspace
    let frame: Frame
    @State private var selected: UUID?
    private var runs: [ClusterRun] { m.project.clusterRuns ?? [] }

    private func ready(_ run: ClusterRun) -> Bool {
        var source = m.project
        source.residual = run.residual
        let indices = run.options.indices
        guard indices.count == run.fingerprints.count, indices.count == run.parents.count,
              run.result.rows.map(\.index) == indices, run.current(source),
              let labels = run.result.assignments, !labels.isEmpty, labels.count % 12 == 0,
              run.result.rows.reduce(0,{ $0 + $1.count }) == labels.count/12 else {return false}
        return run.result.rows.allSatisfy { row in
            frame.samples.indices.contains(row.index) && frame.samples[row.index].sha == source.fingerprints[row.index]
            && row.sizes?.count == run.options.k && row.sizes?.reduce(0,+) == row.count
        }
    }
    private func prompt(_ text: String) -> some View {
        VStack(spacing:14) {
            Image(systemName:"chart.bar.xaxis").font(.system(size:34)).foregroundStyle(Theme.green)
            Text(text).multilineTextAlignment(.center).frame(maxWidth:460)
            Button(m.tr("Open populations","打开分群")) { m.navigate(.clusters) }.buttonStyle(ActionStyle())
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
    }
    var body: some View {
        VStack(spacing:0) {
            if let run = runs.first(where:{$0.id == selected}) ?? m.project.cluster {
                HStack(spacing:12) {
                    Text(m.tr("Exploratory comparison","探索性比较")).sectionHeading()
                    Picker(m.tr("Clustering","分群结果"),selection:Binding(get:{run.id},set:{selected = $0})) {
                        ForEach(runs) { item in Text(item.name).tag(item.id) }
                    }.labelsHidden().frame(width:205)
                    Text(run.options.method + " · \(run.options.k) " + m.tr("clusters","群") + " · " + m.gateLabel(run.options.parent))
                        .lineLimit(1).help(run.options.parent)
                    Spacer(minLength:0)
                    Label(m.tr("Compensation at clustering","沿用分群时补偿"),systemImage:"checkmark.circle")
                        .foregroundStyle(Theme.green).fixedSize()
                }.padding(.horizontal,16).frame(height:46)
                Divider()
                if run.options.indices.count < 2 {
                    prompt(m.tr("Choose a run with at least two tubes clustered together.","请选择至少两管共同分群的结果。"))
                } else if !ready(run) {
                    prompt(m.tr("The samples, cleaning rules or parent changed, or labels are missing. Run clustering again.",
                                "样本、清洗规则或父门已变更，或缺少分群标签。请重新分群。"))
                } else {
                    DifferentialEditor(m:m,frame:frame,run:run).id(run.id)
                }
            } else {
                prompt(m.tr("Cluster samples from both groups in a single run first.","请先将两组样本放在同一次分群中分析。"))
            }
        }.background(Theme.surface)
    }
}

private struct DifferentialEditor: View {
    @ObservedObject var m: Workspace
    @ObservedObject var tasks: BackgroundCalculations
    let frame: Frame, run: ClusterRun
    @State private var input: DifferentialInput
    @State private var threshold = "20"
    @State private var completed: (request: DifferentialInput, output: DifferentialResult)?
    @State private var expression = false
    @State private var selected: String?
    @State private var search = ""
    @State private var byFDR = false
    @State private var explaining = false

    init(m: Workspace, frame: Frame, run: ClusterRun) {
        self.m = m
        tasks = m.calculations
        self.frame = frame
        self.run = run
        _input = State(initialValue:DifferentialInput(run,m.project))
    }
    private var running: Bool { tasks.contains(.tool(.differential)) }
    private var minimum: Int? { Int(threshold).flatMap { $0 > 0 ? $0 : nil } }
    // Check the request before building tube rows. onChange fires after body,
    // so relying on it alone can index a previous result with a new selection.
    private var result: DifferentialResult? {
        guard let completed, completed.request == input, minimum == input.minimum else {return nil}
        return completed.output
    }
    private func compare() {
        guard let minimum, input.confirmed, input.conflicts.isEmpty, !running else {return}
        input.minimum = minimum
        let request = input
        let value = threshold
        m.runTool("differential",request,labels:run.result.assignments) { (reply: DifferentialResult) in
            guard input == request, threshold == value else {return}
            guard reply.matches(request) else {
                m.failure = m.tr("The response does not match the selected run.","分析结果与所选分群不符。")
                return
            }
            selected = nil
            search = ""
            completed = (request,reply)
        }
    }
    private func review(_ row: DifferentialRow, tube: Int? = nil) {
        m.navigate(.clusters)
        m.refreshPopulation(run:run.id) { f in
            f.tube = tube
            f.sampleGroup = nil
            f.bySampleGroup = false
            f.gate = nil
            f.selectGroups([row.cluster])
            if let marker = row.marker { f.marker = marker }
        }
    }
    private func assignment(_ position: Int, conflicts: Set<String>) -> some View {
        let tube = input.tubes[position], sample = frame.samples[tube.index]
        let group = m.project.sampleGroups?[tube.sha] ?? ""
        let invalid = tube.arm != 0 && conflicts.contains(tube.key)
        return VStack(spacing:5) {
            HStack {
                Text(sample.label).lineLimit(1).truncationMode(.middle).help(sample.file)
                Spacer(minLength:0)
                Picker(sample.label,selection:$input.tubes[position].arm) {
                    Text("–").tag(0)
                    Text("A").tag(1)
                    Text("B").tag(2)
                }.labelsHidden().pickerStyle(.segmented).controlSize(.small).frame(width:103)
            }
            HStack {
                Text(group.isEmpty ? "\(tube.count.formatted())" : group).lineLimit(1).help(group)
                Spacer(minLength:0)
                if invalid { Image(systemName:"exclamationmark.circle").foregroundStyle(.orange) }
                TextField(m.tr("Biological ID","生物学样本 ID"),text:$input.tubes[position].replicate)
                    .textFieldStyle(.roundedBorder).frame(width:137).disabled(tube.arm == 0)
            }.font(.system(size:12))
        }.padding(.vertical,6)
    }
    private var setup: some View {
        let included = input.included, conflicts = input.conflicts
        let a = included.filter { $0.arm == 1 }.count, b = included.count-a
        let canRun = a > 0 && b > 0 && conflicts.isEmpty && minimum != nil
        return VStack(alignment:.leading,spacing:9) {
            HStack {
                Text(m.tr("Tubes","样本管")).sectionHeading()
                Spacer()
                Text("A  \(a)     B  \(b)     –  \(input.tubes.count-included.count)").monospacedDigit()
            }
            Text(m.tr("Assign A or B. Use – to omit extra tubes from the same biological sample.",
                      "分配至 A 或 B，同一生物学样本的多余管选 – 排除。")).supporting().fixedSize(horizontal:false,vertical:true)
            Button(m.tr("Fill blank IDs from filenames","用文件名填写空白 ID")) {
                for i in input.tubes.indices where input.tubes[i].key.isEmpty {
                    input.tubes[i].replicate = frame.samples[input.tubes[i].index].label
                }
            }.buttonStyle(.plain).foregroundStyle(Theme.green)
            Divider()
            ScrollView {
                LazyVStack(spacing:0) {
                    ForEach(input.tubes.indices,id:\.self) { i in
                        assignment(i,conflicts:conflicts)
                        Divider()
                    }
                }
            }
            HStack {
                Text(m.tr("Minimum events","最低事件数"))
                Spacer()
                TextField("20",text:$threshold).textFieldStyle(.roundedBorder).frame(width:68)
            }
            if minimum == nil {
                Text(m.tr("Enter a positive integer.","请输入正整数。")).foregroundStyle(.orange)
            } else if !conflicts.isEmpty {
                Text(m.tr("Each included ID must be unique and nonempty.","纳入的 ID 不能为空或重复。")).foregroundStyle(.orange)
            } else if min(a,b) < 2 {
                Text(m.tr("Tests require ≥2 valid IDs per arm.","每组至少 2 个有效 ID 才能检验。")).supporting()
            }
            Toggle(m.tr("I verified independent samples","已核对各管为独立生物学样本"),isOn:$input.confirmed)
                .toggleStyle(.checkbox).disabled(!canRun)
            Button { compare() } label: {
                Text(running ? m.tr("Comparing…","正在比较…") : m.tr("Compare A and B","比较 A 与 B")).frame(maxWidth:.infinity)
            }.buttonStyle(ActionStyle(primary:true)).disabled(!canRun || !input.confirmed || running)
        }.padding(15).frame(width:302).background(Theme.background)
    }

    private var method: some View {
        VStack(alignment:.leading,spacing:10) {
            Text(m.tr("Exploratory · B − A","探索性比较 · B − A")).sectionHeading()
            Text(m.tr("Each independent tube has equal weight. Abundance is the percent of parent events. Expression is the within-cluster median in linear units, using all assigned events and the original compensation.",
                      "每管独立、等权。丰度为该群占父门的百分比。表达采用分群时补偿，计算每管群内所有事件的线性中位数。"))
            Text(m.tr("Minimum events applies to the parent for abundance and the cluster for expression. Low counts remain visible. Rare and absent clusters retain their true abundance, including 0%. Missing expression stays blank.",
                      "丰度以父门事件数、表达以群内事件数判断是否达到阈值。低于阈值的测量值仅展示。稀有群和空群保留实际丰度（含 0%），缺失表达留空。"))
            Text(m.tr("Effects are differences of group means in percentage points or linear units. Two-sided Welch tests need ≥2 valid tubes per arm and nonzero standard error. BH correction covers all testable clusters and markers together.",
                      "效应量为组均值差，单位为百分点或线性强度。双侧 Welch 检验要求每组至少 2 管有效样本且标准误非零。对全部可检验的丰度和表达结果统一进行 BH 校正。"))
        }.fixedSize(horizontal:false,vertical:true).frame(width:355).padding(18)
    }
    private func number(_ value: Double?) -> String {
        value.map { String(format:"%.4g",$0) } ?? "—"
    }
    private func issue(_ code: String?) -> String {
        switch code {
        case "small": return m.tr("Too few IDs","重复不足")
        case "constant": return m.tr("No variance","无变异")
        case "missing": return m.tr("No data","缺有效值")
        case "undefined": return m.tr("Undefined","无法检验")
        case "emptyParent": return m.tr("Empty parent","父门为空")
        case "smallParent": return m.tr("Low parent · excluded","父门事件少 · 排除")
        case "absent": return m.tr("Absent","群为空")
        case "rare": return m.tr("Rare · included","低丰度 · 保留")
        case "low": return m.tr("Low count · excluded","群事件少 · 排除")
        case "invalid": return m.tr("Invalid value","无效值")
        default: return m.tr("Included","纳入")
        }
    }
    private func title(_ row: DifferentialRow) -> String {
        let name = run.options.group(row.cluster)
        return row.marker.map { name + "  " + m.label($0) } ?? name
    }
    private func tableLine(_ row: DifferentialRow?) -> some View {
        HStack(spacing:6) {
            Text(row.map(title) ?? m.tr("Cluster","群体")).lineLimit(1).truncationMode(.middle)
                .frame(minWidth:80,maxWidth:.infinity,alignment:.leading)
            Text(row.map { "\($0.nA)/\($0.nB)" } ?? "n A/B").frame(width:65)
            Text(row.map { number($0.meanA) } ?? m.tr("Mean A","均值 A")).frame(width:70,alignment:.trailing)
            Text(row.map { number($0.meanB) } ?? m.tr("Mean B","均值 B")).frame(width:70,alignment:.trailing)
            Text(row.map { number($0.effect) } ?? "B − A").fontWeight(.medium).frame(width:72,alignment:.trailing)
            Text(row.map { number($0.p) } ?? "P").frame(width:62,alignment:.trailing)
            Text(row.map { number($0.q) } ?? "FDR").frame(width:62,alignment:.trailing)
            Text(row.map { "\($0.low)/\($0.missing)" } ?? m.tr("Low / NA","低 / 缺")).frame(width:67)
            Text(row.map { $0.issue == nil ? "" : issue($0.issue) } ?? m.tr("Status","状态"))
                .lineLimit(1).frame(width:78,alignment:.leading)
        }.font(.system(size:12)).monospacedDigit().frame(height:29).padding(.horizontal,12)
            .foregroundStyle(row == nil ? Theme.muted : Theme.ink)
    }
    private func table(_ rows: [DifferentialRow], active: DifferentialRow) -> some View {
        ScrollView {
            LazyVStack(spacing:1,pinnedViews:[.sectionHeaders]) {
                Section {
                    ForEach(rows) { row in
                        Button { selected = row.id } label: {
                            tableLine(row).background(active.id == row.id ? Theme.pale : Theme.surface).contentShape(Rectangle())
                        }.buttonStyle(.plain).help(title(row)).accessibilityAddTraits(active.id == row.id ? .isSelected : [])
                    }
                } header: { tableLine(nil).background(Theme.surface) }
            }
        }.id(expression)
    }
    private func details(_ row: DifferentialRow) -> some View {
        let tubes = input.included
        return VStack(spacing:0) {
            HStack {
                Text(title(row)).sectionHeading().lineLimit(1).help(title(row))
                Spacer()
                Text(expression ? m.tr("Linear median","线性中位数") : m.tr("% of parent","占父门 %")).supporting()
                Button(m.tr("View cluster","回查群体")) {review(row)}.buttonStyle(.plain).foregroundStyle(Theme.green)
            }.padding(.horizontal,14).frame(height:36).background(Theme.background)
            ScrollView {
                LazyVStack(spacing:0) {
                    ForEach(tubes.indices,id:\.self) { i in
                        let tube = tubes[i], sample = frame.samples[tube.index]
                        HStack(spacing:8) {
                            Text(tube.arm == 1 ? "A" : "B").fontWeight(.semibold).foregroundStyle(Theme.green)
                            Text(tube.replicate).frame(width:100,alignment:.leading).help(tube.replicate)
                            Text(sample.label).frame(maxWidth:.infinity,alignment:.leading).help(sample.file)
                            Text("\(tube.sizes[row.cluster]) / \(tube.count)").frame(width:128,alignment:.trailing)
                                .help(m.tr("Cluster / parent events","群事件数 / 父门事件数"))
                            Text(number(row.values[i])).frame(width:82,alignment:.trailing)
                            Text(issue(row.states[i])).frame(width:144,alignment:.leading)
                                .foregroundStyle(row.states[i] == "ok" ? Theme.muted : .orange)
                            Button {review(row,tube:tube.index)} label: { Image(systemName:"arrow.up.right.circle") }
                                .buttonStyle(.plain).foregroundStyle(Theme.green).help(m.tr("View tube","回查此管"))
                        }.lineLimit(1).truncationMode(.middle).font(.system(size:12)).monospacedDigit()
                            .frame(height:27).padding(.horizontal,14)
                    }
                }
            }
        }
    }
    private func results(_ output: DifferentialResult) -> some View {
        let visible = output.rows.filter { ($0.marker != nil) == expression && (search.isEmpty || title($0).localizedCaseInsensitiveContains(search)) }
        let rows = byFDR ? visible.sorted { ($0.q ?? 2) < ($1.q ?? 2) } : visible
        return VStack(spacing:0) {
            HStack(spacing:12) {
                Picker("",selection:$expression) {
                    Text(m.tr("Abundance","丰度")).tag(false)
                    Text(m.tr("Expression","标记表达")).tag(true)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                SearchField(placeholder:m.tr("Cluster or marker","群体或标记"),text:$search).frame(maxWidth:190)
                Toggle(m.tr("Sort by FDR","按 FDR 排序"),isOn:$byFDR).toggleStyle(.checkbox)
                Spacer(minLength:2)
                Menu {
                    Button(m.tr("All contrasts","全部比较结果")) {export(output,details:false)}
                    Button(m.tr("All tube values","全部逐管明细")) {export(output,details:true)}
                } label: { Label("CSV",systemImage:"square.and.arrow.up") }.fixedSize()
                Button {explaining = true} label: {Image(systemName:"info.circle")}
                    .buttonStyle(.plain).popover(isPresented:$explaining) {method}
            }.padding(.horizontal,14).frame(height:48)
            Divider()
            if let active = rows.first(where:{$0.id == selected}) ?? rows.first {
                GeometryReader { proxy in
                    VStack(spacing:0) {
                        table(rows,active:active).frame(height:proxy.size.height * 0.56)
                        Divider()
                        details(active)
                    }
                }
            } else {
                Text(m.tr("No matches. Clear the search to show all rows.","没有匹配项，清空搜索可显示全部结果。")).supporting()
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
            }
            Divider()
            HStack {
                Text(expression ? m.tr("Mean of tube medians · linear units","逐管中位数的均值 · 线性单位") :
                        m.tr("Mean parent % · effect in pp","平均占父门 % · 效应量为百分点"))
                Spacer()
                Text(m.tr("Two-sided Welch · BH across \(output.tested) tests","双侧 Welch · 共 \(output.tested) 项 BH 校正"))
            }.supporting().padding(.horizontal,14).frame(height:31)
        }.onChange(of:expression) { _,_ in search = ""; selected = nil }
    }
    var body: some View {
        HStack(spacing:0) {
            setup
            Divider()
            if let result {
                results(result)
            } else {
                VStack(alignment:.leading,spacing:4) {
                    method
                    Text(m.tr("Group and ID edits apply only to this comparison.","本页分组与 ID 编辑仅用于此次比较。"))
                        .supporting().padding(.horizontal,18)
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            }
        }
        .onChange(of:input.tubes) { _,_ in input.confirmed = false; completed = nil }
        .onChange(of:threshold) { _,_ in completed = nil }
        .onChange(of:input.confirmed) { _,valid in if !valid {completed = nil} }
        .onChange(of:m.project.sampleGroups) { _,_ in reset() }
        .onChange(of:m.project.biologicalIDs) { _,_ in reset() }
        .onChange(of:run.options) { _,_ in reset() }
        .onChange(of:m.analysisExportRequest) {
            if m.panel == .differential, let result { export(result,details:false) }
        }
        .onChange(of:run.result.assignments) { _,_ in reset() }
    }
    private func reset() {
        input = DifferentialInput(run,m.project)
        completed = nil
    }
    private func export(_ output: DifferentialResult, details: Bool) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = details ? "CytoRhytm-differential-tubes.csv" : "CytoRhytm-differential.csv"
        guard panel.runModal() == .OK, let url = panel.url, result != nil, output.matches(input) else {return}
        let export = DifferentialCSV(input:input,result:output,run:run,samples:frame.samples,channels:frame.channels,doc:m.project)
        m.calculate(.export(UUID()),m.tr("Exporting CSV","正在导出 CSV")) { _,_ in
            try export.data(details:details).write(to:url,options:.atomic)
        } apply: { _ in
            m.exportURL = url
            m.note = m.tr("CSV saved","CSV 已保存")
        }
    }
}

private struct DifferentialCSV {
    let input: DifferentialInput, result: DifferentialResult, run: ClusterRun
    let samples: [Sample], channels: [Channel], doc: Project

    func data(details: Bool) throws -> Data {
        func quote(_ value: String) -> String {
            "\"" + spreadsheetLabel(value).replacingOccurrences(of:"\"",with:"\"\"") + "\""
        }
        func numeric(_ value: Double?) -> String { value.map { String($0) } ?? "" }
        var csv = Data()
        func line(_ values: [String]) {
            csv.append(contentsOf:values.joined(separator:",").utf8)
            csv.append(10)
        }
        let tubes = input.included
        let header = ["analysis","run_id","run","parent","mode","residual_applied","minimum_events","cluster","metric","detector","marker"]
        let detailFields = ["arm","biological_id","sample","sha256","project_group","wsp_matrix","cluster_events","parent_events","value","state","included_in_mean"]
        let summaryFields = ["n_A","n_B","mean_A","mean_B","effect_B_minus_A","effect_unit","p_welch_two_sided","q_BH","tests","low","missing","issue"]
        line(header + (details ? detailFields : summaryFields))
        let prefix = ["exploratory",run.id.uuidString,quote(run.name),quote(input.parent),quote(doc.mode),input.adjusted ? "1" : "0",String(input.minimum)]
        for row in result.rows {
            let marker = channels.first { $0.name == row.marker }?.marker ?? ""
            let fields = prefix + [run.options.group(row.cluster),row.marker == nil ? "parent_percent" : "linear_median",
                                   quote(row.marker ?? ""),quote(marker)]
            if details {
                for (i,tube) in tubes.enumerated() {
                    let sample = samples[tube.index], state = row.states[i]
                    let sampleFields = [tube.arm == 1 ? "A" : "B",quote(tube.replicate),quote(sample.file),sample.sha,
                                        quote(doc.sampleGroups?[sample.sha] ?? ""),doc.wspMatrices?[sample.sha] == nil ? "0" : "1"]
                    let measurement = [String(tube.sizes[row.cluster]),String(tube.count),numeric(row.values[i]),state,
                                       state == "ok" || state == "rare" ? "1" : "0"]
                    line(fields + sampleFields + measurement)
                }
            } else {
                let estimates = [String(row.nA),String(row.nB),numeric(row.meanA),numeric(row.meanB),
                                 numeric(row.effect),row.marker == nil ? "percentage_points" : "linear"]
                let tests = [numeric(row.p),numeric(row.q),String(result.tested),String(row.low),String(row.missing),row.issue ?? ""]
                line(fields + estimates + tests)
            }
        }
        return csv
    }
}
