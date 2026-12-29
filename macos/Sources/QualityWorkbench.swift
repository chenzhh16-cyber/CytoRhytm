import SwiftUI
import Charts
import UniformTypeIdentifiers

private enum QualityMode: String, CaseIterable, Codable {
    case acquisition, pearson, spearman, pca
    func title(_ m: Workspace) -> String {
        switch self {
        case .acquisition: return m.tr("Acquisition QC","采集质控")
        case .pearson: return "Pearson"
        case .spearman: return "Spearman"
        case .pca: return "PCA"
        }
    }
}

private struct QualityInput: Encodable {
    let mode: QualityMode
    var channel: String?
    var bins: Int?
    var indices: [Int] = []
    var matrix: [[Double?]] = []
}

private struct QualityBin: Decodable {
    let start, end: Double
    let count: Int
    let rate, q1, median, q3: Double?
    let flags: [String]
}

private struct TubeQC: Decodable {
    let index, total: Int
    let unit: String
    let issues: [String]
    let bins: [QualityBin]
    var flagged: Int { bins.filter { !$0.flags.isEmpty }.count }
    var review: Bool { !issues.isEmpty || flagged > 0 }
}

private struct QualityPair: Decodable {
    let x, y, n: Int
    let r: Double?
}

private struct QualityPCA: Decodable {
    let features, rows: [Int]
    let variance: [Double]
    let scores, weights: [[Double]]
}

private struct QualityResult: Decodable {
    let tubes: [TubeQC]?
    let pairs: [QualityPair]?
    let pca: QualityPCA?
}

private struct QualityMetric: Hashable {
    let gate: String
    let column: StatColumn
    let channel: Int?

    static func choices(_ table: StatTable) -> [QualityMetric] {
        guard let result = table.result, table.waiting != true else { return [] }
        let opts = table.options
        let columns = result.statAxes == nil ? ["count","mean","median"].map { StatColumn(key:$0) } : opts.displayColumns
        var seen = Set<String>(), metrics = [QualityMetric]()
        for row in result.rows {
            let gate = row.gate ?? opts.parent
            guard seen.insert(gate).inserted else { continue }
            for c in columns {
                if StatMetric.intensity.contains(c.key) {
                    for j in opts.features.indices { metrics.append(Self(gate:gate,column:c,channel:j)) }
                } else {
                    metrics.append(Self(gate:gate,column:c,channel:nil))
                }
            }
        }
        return metrics
    }

    func label(_ m: Workspace, _ table: StatTable) -> String {
        var parts = [m.gateLabel(gate)]
        if let channel { parts.append(m.label(table.options.features[channel])) }
        parts.append(column.title(m,table.options))
        return parts.joined(separator:" · ")
    }

    // Same lookup as Statistics. Missing gates stay nil, empty gates may have a real zero.
    static func input(_ mode: QualityMode, _ table: StatTable, _ metrics: [QualityMetric]) -> QualityInput? {
        guard let result = table.result, table.waiting != true else { return nil }
        var byTube = [Int:[String:SummaryRow]]()
        let gates = Set(metrics.map(\.gate))
        for row in result.rows {
            let gate = row.gate ?? table.options.parent
            if gates.contains(gate) {
                guard byTube[row.index,default:[:]].updateValue(row, forKey:gate) == nil else { return nil }
            }
        }
        let indices = table.options.indices
        let matrix = indices.map { i in
            metrics.map { metric -> Double? in
                guard let row = byTube[i]?[metric.gate] else { return nil }
                if let j = metric.column.reference, row.comparison(j).refMissing == true { return nil }
                return row.value(metric.column.key, metric.channel ?? 0, reference:metric.column.reference ?? 0)
            }
        }
        return QualityInput(mode:mode,indices:indices,matrix:matrix)
    }
}

private func qualityNumber(_ value: Double?) -> String {
    value.map { String(format:"%.5g",$0) } ?? "—"
}

private struct QualityReport {
    let input: QualityInput
    let output: QualityResult
    let labels: [String]
    let table: String

    func csv(samples: [Sample]) -> Data {
        var data = Data()
        func line(_ fields: [String]) {
            data.append(contentsOf:(fields.joined(separator:",") + "\r\n").utf8)
        }
        func quote(_ s: String) -> String {
            "\"" + spreadsheetLabel(s).replacingOccurrences(of:"\"",with:"\"\"") + "\""
        }
        func num(_ n: Double?) -> String { n.map { String($0) } ?? "" }
        func sample(_ i: Int) -> [String] { [quote(samples[i].file), "s_" + samples[i].sha.prefix(20)] }
        if let tubes = output.tubes {
            line(["sample","sample_id","channel","acquired","issues","unit","start","end","count",
                  "events_per_unit","q1","median","q3","flags"])
            for t in tubes {
                let prefix = sample(t.index) + [quote(input.channel ?? ""),String(t.total),
                                                quote(t.issues.joined(separator:"|")),quote(t.unit)]
                if t.bins.isEmpty { line(prefix + Array(repeating:"",count:8)) }
                for b in t.bins {
                    line(prefix + [num(b.start),num(b.end),String(b.count),num(b.rate),
                                   num(b.q1),num(b.median),num(b.q3),quote(b.flags.joined(separator:"|"))])
                }
            }
        } else if let pairs = output.pairs {
            line(["table","method","x","y","paired_tubes","coefficient"])
            for p in pairs {
                line([quote(table),input.mode.rawValue,quote(labels[p.x]),quote(labels[p.y]),String(p.n),num(p.r)])
            }
        } else if let p = output.pca {
            line(["table","kind","sample","sample_id","metric","PC1","PC2"])
            func axes(_ a: [Double]) -> [String] { [num(a.first),num(a.dropFirst().first)] }
            line([quote(table),"variance_fraction","","",""] + axes(p.variance))
            for i in labels.indices {
                let j = p.features.firstIndex(of:i)
                let weights = j.flatMap { p.weights.indices.contains($0) ? p.weights[$0] : nil }
                line([quote(table), j == nil ? "excluded_metric" : "weight","","",quote(labels[i])] + axes(weights ?? []))
            }
            let lookup = Dictionary(uniqueKeysWithValues:zip(p.rows,p.scores))
            for (i,index) in input.indices.enumerated() {
                let kind = lookup[i] == nil ? "no_score" : "score"
                line([quote(table),kind] + sample(index) + [""] + axes(lookup[i] ?? []))
            }
        }
        return data
    }
}

struct QualityWorkbench: View {
    @ObservedObject var m: Workspace
    let frame: Frame
    @State private var mode = QualityMode.acquisition
    @State private var channel = ""
    @State private var bins = 50
    @State private var tube = 0
    @State private var tableID: UUID?
    @State private var selected = Set<QualityMetric>()
    @State private var search = ""
    @State private var report: QualityReport?
    @State private var generation = UUID()

    private var channels: [Channel] { frame.channels.filter { $0.role != "time" } }
    private var tables: [StatTable] { m.project.tables ?? [] }
    private var table: StatTable? { tables.first { $0.id == tableID } }
    private var acquisition: Bool { mode == .acquisition }
    private var hint: String? {
        if frame.samples.isEmpty { return m.tr("Import FCS samples first.","请先导入 FCS 样本。") }
        if frame.hasPendingSamples || m.importing { return m.tr("Waiting for samples…","正在等待样本就绪…") }
        if acquisition {
            return channels.contains { $0.name == channel } ? nil : m.tr("Select a non-time channel.","请选一个非时间通道。")
        }
        guard let table, table.result != nil, table.waiting != true else {
            return m.tr("Run a per-tube table in Statistics first, or select a completed table.",
                        "请先在「统计」中生成逐管统计表，或选择已完成的表。")
        }
        if table.options.indices.count < 3 { return m.tr("Use a table with at least 3 tubes.","请选择至少含 3 管的统计表。") }
        if selected.count < 2 { return m.tr("Select 2–32 metrics. Each tube is one observation.","请选择 2–32 项指标。每管对应一个观测值。") }
        return nil
    }

    private func invalidate() {
        generation = UUID()
        report = nil
    }

    private func configure() {
        invalidate()
        tube = frame.samples.indices.contains(m.project.selected) ? m.project.selected : 0
        channel = channels.first { $0.name == "FSC-A" }?.name ?? channels.first?.name ?? ""
        let ready = tables.filter { $0.result != nil && $0.waiting != true }
        tableID = (ready.first { $0.id == m.project.selectedTable } ?? ready.first ?? tables.first)?.id
        selected = []
        search = ""
    }

    private func run() {
        guard hint == nil else { return }
        var input = QualityInput(mode:mode,channel:channel,bins:bins)
        var titles = [String]()
        if !acquisition {
            guard let table else { return }
            let metrics = QualityMetric.choices(table).filter(selected.contains)
            guard metrics.count == selected.count, let values = QualityMetric.input(mode,table,metrics) else {
                m.failure = m.tr("Recalculate this statistics table.","请重新计算这张统计表。")
                return
            }
            input = values
            titles = metrics.map { $0.label(m,table) }
        }
        invalidate()
        let token = generation, name = table?.name ?? ""
        m.runTool("quality",input) { (result: QualityResult) in
            guard generation == token else { return }
            report = QualityReport(input:input,output:result,labels:titles,table:name)
        }
    }

    private func export() {
        guard let report else { return }
        let token = generation
        let dialog = NSSavePanel()
        dialog.allowedContentTypes = [.commaSeparatedText]
        dialog.nameFieldStringValue = "CytoRhytm-\(mode.rawValue).csv"
        guard dialog.runModal() == .OK, let url = dialog.url, generation == token else { return }
        let samples = frame.samples
        m.calculate(.export(UUID()),m.tr("Exporting CSV","正在导出 CSV")) { _,_ in
            try report.csv(samples:samples).write(to:url,options:.atomic)
        } apply: { _ in
            m.exportURL = url
            m.note = m.tr("CSV saved","CSV 已保存")
        }
    }

    private var acquisitionSetup: some View {
        VStack(alignment:.leading,spacing:10) {
            Text(m.tr("Signal channel","信号通道")).sectionHeading()
            Picker("",selection:$channel) {
                ForEach(channels) { c in Text(c.label).tag(c.name) }
            }.labelsHidden()
            Text(m.tr("Maximum bins","最大分箱数")).sectionHeading()
            Picker("",selection:$bins) {
                ForEach([10,25,50,100,200],id:\.self) { Text(String($0)).tag($0) }
            }.labelsHidden().pickerStyle(.segmented)
            Text(m.tr("All acquired events, before cleaning and gating. Flags never remove events.",
                      "检查清洗与圈门前的全部采集事件。标记异常不会剔除事件。")).supporting().fixedSize(horizontal:false,vertical:true)
            Divider()
            if let tubes = report?.output.tubes {
                let count = tubes.filter(\.review).count
                Text(m.tr("Review \(count) of \(tubes.count) tubes","\(tubes.count) 管中有 \(count) 管需复核")).sectionHeading()
                ScrollView {
                    LazyVStack(spacing:2) {
                        ForEach(tubes,id:\.index) { item in
                            let active = tube == item.index
                            let sample = frame.samples[item.index]
                            Button { tube = item.index } label: {
                                HStack {
                                    Image(systemName:item.review ? "exclamationmark.triangle" : "checkmark.circle")
                                        .foregroundStyle(item.review ? Color.orange : Theme.green)
                                    Text(sample.label).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Text("\(item.flagged)/\(item.bins.count)").supporting().monospacedDigit()
                                }.padding(7).background(active ? Theme.pale : .clear,in:RoundedRectangle(cornerRadius:6))
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain).help(sample.file)
                        }
                    }
                }
            } else { Spacer() }
        }
    }

    private func metricControls(_ table: StatTable) -> some View {
        let choices = QualityMetric.choices(table)
        let shown = search.isEmpty ? choices : choices.filter { $0.label(m,table).localizedCaseInsensitiveContains(search) }
        return VStack(alignment:.leading,spacing:10) {
            HStack {
                Text(m.tr("Metrics","指标")).sectionHeading()
                Text("\(selected.count) / 32").supporting()
                Spacer()
                Button(m.tr("Clear","清空")) { selected = [] }.buttonStyle(.plain).foregroundStyle(Theme.green)
            }
            SearchField(placeholder:m.tr("Gate, channel or metric","搜索门、通道或指标"),text:$search)
            ScrollView {
                LazyVStack(alignment:.leading,spacing:9) {
                    if shown.isEmpty { Text(m.tr("No matching metrics","没有匹配的指标")).supporting() }
                    ForEach(shown,id:\.self) { item in
                        let title = item.label(m,table)
                        Toggle(title,isOn:Binding(get:{ selected.contains(item) },set:{ enabled in
                            if enabled { selected.insert(item) } else { selected.remove(item) }
                        })).toggleStyle(.checkbox).lineLimit(2).help(title)
                            .disabled(selected.count >= 32 && !selected.contains(item))
                    }
                }.frame(maxWidth:.infinity,alignment:.leading)
            }
        }
    }

    private var statisticsSetup: some View {
        VStack(alignment:.leading,spacing:11) {
            Text(m.tr("Statistics table","统计表")).sectionHeading()
            if tables.isEmpty {
                Button(m.tr("Open Statistics","打开统计")) { m.navigate(.statistics) }.buttonStyle(ActionStyle())
            } else {
                Picker("",selection:$tableID) {
                    ForEach(tables) { t in
                        Text(t.name + " · \(t.options.indices.count) " + m.tr("tubes","管")).tag(Optional(t.id))
                    }
                }.labelsHidden()
            }
            if let table, table.result != nil, table.waiting != true {
                metricControls(table)
            } else { Spacer() }
        }
    }

    private var mainPane: some View {
        VStack(spacing:0) {
            HStack(spacing:10) {
                Picker("",selection:$mode) {
                    ForEach(QualityMode.allCases,id:\.self) { item in Text(item.title(m)).tag(item) }
                }.labelsHidden().pickerStyle(.segmented).frame(maxWidth:420)
                Spacer()
                Button(m.tr("Export CSV","导出 CSV"),action:export).buttonStyle(ActionStyle()).disabled(report == nil)
                Button(m.tr("Run","运行"),action:run).buttonStyle(ActionStyle(primary:true)).disabled(hint != nil)
            }.padding(.horizontal,20).frame(height:56)
            Divider()
            if let report, let tubes = report.output.tubes, tubes.indices.contains(tube) {
                QualityTrace(m:m,tube:tubes[tube],label:frame.samples[tube].label,channel:m.label(channel)).id(tube)
            } else if let report {
                QualityExploration(m:m,report:report,samples:frame.samples).id(generation)
            } else {
                Spacer()
                Image(systemName:acquisition ? "waveform.path.ecg" : "chart.dots.scatter").font(.system(size:30)).foregroundStyle(Theme.green)
                Text(mode.title(m)).font(.title2.weight(.semibold)).padding(.vertical,12)
                Text(hint ?? (acquisition
                     ? m.tr("Run to compare event rates and signal distributions over time for each tube.",
                            "运行后可逐管查看采集速率和信号分布随时间的变化。")
                     : m.tr("Run to explore the selected per-tube metrics.","运行后查看所选指标在样本间的关系。")))
                    .multilineTextAlignment(.center).frame(maxWidth:420).foregroundStyle(Theme.muted)
                Spacer()
            }
        }.canvasPane()
    }

    var body: some View {
        HStack(spacing:0) {
            Group {
                if acquisition { acquisitionSetup } else { statisticsSetup }
            }.padding(16).workbenchRail()
            mainPane
        }.font(.system(size:13)).foregroundStyle(Theme.ink).tint(Theme.green)
            .onAppear(perform:configure)
            .onChange(of:m.analysisExportRequest) { if m.panel == .quality { export() } }
            .onChange(of:m.project) { configure() }
            .onChange(of:m.language) { invalidate() }
            .onChange(of:tableID) { selected = []; search = ""; invalidate() }
            .onChange(of:selected) { invalidate() }
            .onChange(of:channel) { invalidate() }
            .onChange(of:bins) { invalidate() }
            .onChange(of:mode) { invalidate() }
    }
}

private struct QualityTrace: View {
    let m: Workspace
    let tube: TubeQC
    let label, channel: String
    @State private var cursor: Double?

    private func message(_ code: String) -> String {
        switch code {
        case "empty": return m.tr("No events","无事件")
        case "noTime": return m.tr("No time channel","缺少时间通道")
        case "ambiguous": return m.tr("Multiple clocks","时间通道不唯一")
        case "invalidTime": return m.tr("Invalid time","时间值无效")
        case "reversed": return m.tr("Clock moved backwards","时间回退")
        case "flatTime": return m.tr("Constant time","时间恒定")
        case "fewBins": return m.tr("Too few bins to screen rate or signal","分箱不足，未判断速率与信号异常")
        case "sparse": return m.tr("Too few populated bins for signal QC","有效分箱不足，未判断信号偏移")
        case "gap": return m.tr("Empty bin","分箱内无事件")
        case "low": return m.tr("Low rate","速率偏低")
        case "high": return m.tr("High rate","速率偏高")
        case "shift": return m.tr("Signal shift","信号偏移")
        default: return code
        }
    }

    private var timed: Bool { tube.bins.first?.rate != nil }
    private var axis: String { timed ? m.tr("Time","时间") + " (\(tube.unit))" : m.tr("Event index","事件序号") }
    private var domain: ClosedRange<Double> { (tube.bins.first?.start ?? 0)...(tube.bins.last?.end ?? 1) }

    private var rateChart: some View {
        Chart(tube.bins,id:\.start) { b in
            RectangleMark(xStart:.value("x",b.start),xEnd:.value("x",b.end),
                          yStart:.value("y",0.0),yEnd:.value("y",b.rate ?? 0))
                .foregroundStyle(b.flags.contains(where:{ $0 != "shift" }) ? Color.orange : Theme.green.opacity(0.65))
            if b.count == 0 {
                RectangleMark(xStart:.value("x",b.start),xEnd:.value("x",b.end))
                    .foregroundStyle(Color.orange.opacity(0.26))
            }
        }.chartXScale(domain:domain).chartXSelection(value:$cursor).frame(height:105)
    }

    private var signalChart: some View {
        Chart(tube.bins,id:\.start) { b in
            if let low = b.q1, let high = b.q3, let y = b.median {
                let ink = b.flags.contains("shift") ? Color.orange : Theme.green
                RectangleMark(xStart:.value("x",b.start),xEnd:.value("x",b.end),
                              yStart:.value("y",low),yEnd:.value("y",high))
                    .foregroundStyle(ink.opacity(0.22))
                RuleMark(xStart:.value("x",b.start),xEnd:.value("x",b.end),y:.value("y",y))
                    .foregroundStyle(ink).lineStyle(StrokeStyle(lineWidth:2.5))
            }
        }.chartXScale(domain:domain).chartYScale(domain:.automatic(includesZero:false))
            .chartXSelection(value:$cursor).frame(height:140)
    }

    private func interval(_ bin: QualityBin) -> String {
        timed ? "\(qualityNumber(bin.start)) – \(qualityNumber(bin.end)) \(tube.unit)"
              : "\(Int(bin.start + 0.5)) – \(Int(bin.end - 0.5))"
    }

    private func details(_ b: QualityBin) -> some View {
        HStack(spacing:15) {
            Text(interval(b)).frame(minWidth:120,alignment:.leading)
            Text(m.tr("\(b.count) events","\(b.count) 个事件"))
            if let rate = b.rate { Text(qualityNumber(rate) + " / " + tube.unit) }
            Text("P50  " + qualityNumber(b.median))
            Spacer()
            Text(b.flags.map(message).joined(separator:" · ")).foregroundStyle(.orange)
        }.font(.system(size:12)).monospacedDigit()
    }

    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:10) {
                HStack {
                    Text(label).font(.title3.weight(.semibold)).lineLimit(1).truncationMode(.middle).help(label)
                    Spacer()
                    Text(m.tr("\(tube.total) events · \(tube.flagged) of \(tube.bins.count) bins flagged",
                              "\(tube.total) 个事件 · \(tube.flagged)/\(tube.bins.count) 箱需复核")).supporting().fixedSize()
                }
                if !tube.issues.isEmpty {
                    Text(tube.issues.map(message).joined(separator:" · ")).foregroundStyle(.orange)
                }
                if !tube.bins.isEmpty {
                    if timed {
                        Text(m.tr("Events / ","事件数 / ") + tube.unit + "   ·   " + axis).sectionHeading()
                        rateChart
                    } else {
                        Text(m.tr("Using acquisition order. Rate cannot be estimated.","改用采集顺序，无法估计速率。")).supporting()
                    }
                    HStack {
                        Text(channel).sectionHeading()
                        Spacer()
                        Text(m.tr("Median and middle 50%","中位数和四分位区间") + "   ·   " + axis).supporting()
                    }
                    signalChart
                    if let cursor, let b = tube.bins.first(where:{ $0.end > cursor }) ?? tube.bins.last {
                        details(b)
                    } else {
                        Text(m.tr("Point to a bin for details. Orange marks intervals to review.",
                                  "将指针移到图上查看分箱详情。橙色标出需复核的区间。")).supporting()
                    }
                    Divider()
                    ForEach(tube.bins.filter { !$0.flags.isEmpty },id:\.start) { b in details(b) }
                    Text(m.tr("Bins adapt to event count and clock resolution. With ≥5 bins, compare counts to the nonempty median (4 × the larger of scaled MAD and √median). Allow at least one average tick of events for clock rounding. Signal shifts use ≥5 bins of ≥20 events and exceed both 4 scaled MADs of medians and half the typical IQR. Scaled MAD = 1.4826 × MAD.",
                              "按事件量和时钟分辨率调整分箱。至少 5 箱时，以非空箱计数中位数为基准，偏差超过 4 倍尺度时标记速率异常，尺度取校正 MAD 与中位数平方根的较大值。为避免时钟取整误报，阈值不低于每个时间刻度的平均事件数。至少 5 箱各含 ≥20 个事件时检验信号，箱中位数偏差须同时超过 4 倍校正 MAD 和各箱四分位距中位数的一半。校正 MAD = 1.4826 × MAD。"))
                        .supporting().fixedSize(horizontal:false,vertical:true).padding(.top,4)
                }
            }.padding(20).frame(maxWidth:.infinity,alignment:.leading)
        }
    }
}

private struct QualityPoint: Identifiable {
    let id: Int
    let x, y: Double
}

private struct QualityScatter: View {
    let m: Workspace
    let samples: [Sample]
    let points: [QualityPoint]
    let xTitle, yTitle: String
    var rankOne = false
    @State private var focus: Int?

    private var scatter: some View {
        Chart(points) { point in
            PointMark(x:.value("x",point.x),y:.value("y",point.y))
                .symbolSize(focus == point.id ? 100 : 45)
                .foregroundStyle(focus == point.id ? Color.orange : Theme.green.opacity(0.78))
        }.chartXScale(domain:.automatic(includesZero:false))
            .chartYScale(domain:.automatic(includesZero:false))
            .chartYAxis(rankOne ? .hidden : .automatic)
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in
                            guard case .active(let position) = phase, let area = proxy.plotFrame else {
                                focus = nil
                                return
                            }
                            let origin = geometry[area].origin
                            var nearest: Int?, distance = CGFloat(18)
                            for point in points {
                                guard let xy = proxy.position(for:(x:point.x,y:point.y)) else { continue }
                                let d = hypot(xy.x + origin.x - position.x,xy.y + origin.y - position.y)
                                if d < distance { nearest = point.id; distance = d }
                            }
                            focus = nearest
                        }
                }
            }.frame(height:rankOne ? 95 : 190)
    }
    var body: some View {
        VStack(alignment:.leading,spacing:7) {
            if !rankOne { Text("Y   " + yTitle).sectionHeading() }
            scatter
            Text("X   " + xTitle).sectionHeading().frame(maxWidth:.infinity)
            if let point = points.first(where:{ $0.id == focus }) {
                Text(samples[point.id].label + "    X  " + qualityNumber(point.x)
                     + (rankOne ? "" : "    Y  " + qualityNumber(point.y))).lineLimit(1).supporting()
            } else {
                Text(m.tr("Each dot is one tube. Hover to identify it.","每个点代表一管。悬停查看样本名。")).supporting()
            }
            DisclosureGroup(m.tr("Tube values","逐管数值")) {
                LazyVStack(alignment:.leading,spacing:5) {
                    ForEach(points) { point in
                        HStack {
                            Text(samples[point.id].label).lineLimit(1).help(samples[point.id].file)
                            Spacer()
                            Text(qualityNumber(point.x)).frame(width:110,alignment:.trailing)
                            if !rankOne { Text(qualityNumber(point.y)).frame(width:110,alignment:.trailing) }
                        }.monospacedDigit().padding(3)
                            .background(focus == point.id ? Theme.pale : .clear)
                            .onHover { focus = $0 ? point.id : nil }
                    }
                }
            }.font(.system(size:12))
        }
    }
}

private struct QualityExploration: View {
    let m: Workspace
    let report: QualityReport
    let samples: [Sample]
    @State private var pairIndex: Int?
    private var labels: [String] { report.labels }

    private func pairRow(_ pair: QualityPair, active: Bool) -> some View {
        HStack(spacing:8) {
            VStack(alignment:.leading,spacing:2) {
                Text(labels[pair.x]).lineLimit(1).help(labels[pair.x])
                Text(labels[pair.y]).lineLimit(1).help(labels[pair.y])
            }
            Spacer()
            Text("n = \(pair.n)").supporting().fixedSize()
            ZStack {
                Rectangle().fill(Theme.border).frame(width:1,height:19)
                if let r = pair.r {
                    Capsule().fill(r < 0 ? Color.blue : Theme.green)
                        .frame(width:abs(r)*56,height:7).offset(x:r*28)
                }
            }.frame(width:112)
            Text(pair.r.map { String(format:"%+.3f",$0) } ?? "—").monospacedDigit().frame(width:64)
        }.padding(7).background(active ? Theme.pale : Theme.background,in:RoundedRectangle(cornerRadius:6))
            .contentShape(Rectangle())
    }

    private func correlations(_ pairs: [QualityPair]) -> some View {
        let current = pairIndex ?? pairs.firstIndex { $0.r != nil } ?? 0
        let pair = pairs[current]
        let points = report.input.matrix.indices.compactMap { i -> QualityPoint? in
            let row = report.input.matrix[i]
            guard let x = row[pair.x], let y = row[pair.y] else { return nil }
            return QualityPoint(id:report.input.indices[i],x:x,y:y)
        }
        let method = report.input.mode == .spearman ? "Spearman ρ" : "Pearson r"
        return VStack(alignment:.leading,spacing:12) {
            Text(method + " = " + qualityNumber(pair.r) + "    ·    n = \(pair.n)").font(.title3.weight(.semibold))
            if pair.r != nil {
                QualityScatter(m:m,samples:samples,points:points,xTitle:labels[pair.x],yTitle:labels[pair.y]).id(current)
            } else {
                Text(m.tr("Fewer than 3 paired tubes or a constant metric. Select another pair.",
                          "成对有效样本少于 3 管，或指标为常数。请另选一对指标。")).foregroundStyle(.orange)
            }
            Text(m.tr("Select a pair below. Each coefficient uses available pairs only. The plot shows original values.",
                      "点击下方指标对切换。每对指标仅使用两项均有效的样本，散点图显示原始统计值。")).supporting()
            LazyVStack(spacing:4) {
                ForEach(pairs.indices,id:\.self) { i in
                    Button { pairIndex = i } label: { pairRow(pairs[i],active:current == i) }.buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder private func pca(_ p: QualityPCA) -> some View {
        let excluded = labels.indices.filter { !p.features.contains($0) }.map { labels[$0] }
        let rankOne = p.variance.count == 1
        if !p.variance.isEmpty {
            let points = p.rows.enumerated().map { j, i in
                QualityPoint(id:report.input.indices[i],x:p.scores[j][0],y:rankOne ? 0 : p.scores[j][1])
            }
            Text(m.tr("PCA · \(p.rows.count) complete tubes","PCA · \(p.rows.count) 管完整样本")).font(.title3.weight(.semibold))
            QualityScatter(m:m,samples:samples,points:points,xTitle:"PC1 · " + percent(100*p.variance[0]),
                           yTitle:rankOne ? "" : "PC2 · " + percent(100*p.variance[1]),rankOne:rankOne)
            if rankOne {
                Text(m.tr("Only PC1 has nonzero variance.","仅第一主成分的方差非零。")).supporting()
            }
            HStack {
                Text(m.tr("Component weights","主成分权重")).sectionHeading()
                Spacer()
                Text("PC1").frame(width:88)
                if !rankOne { Text("PC2").frame(width:88) }
            }
            ForEach(p.features.indices,id:\.self) { k in
                HStack {
                    Text(labels[p.features[k]]).lineLimit(2)
                    Spacer()
                    ForEach(p.variance.indices,id:\.self) { j in
                        let weight = p.weights[k][j]
                        Text(String(format:"%+.4f",weight)).monospacedDigit().frame(width:88,height:24)
                            .background((weight < 0 ? Color.blue : Theme.green).opacity(abs(weight)*0.3),
                                        in:RoundedRectangle(cornerRadius:4))
                    }
                }
            }
        } else {
            Text(m.tr("PCA needs ≥2 variable metrics and ≥3 complete tubes. Try fewer missing values.",
                      "PCA 需要至少 2 项可变指标和 3 管完整样本。请改选缺失值较少的指标。")).foregroundStyle(.orange)
        }
        if !excluded.isEmpty {
            Text(m.tr("Constant or insufficient data · ","常数或数据不足，未使用 · ") + excluded.joined(separator:", ")).supporting()
        }
        let missing = report.input.indices.count - p.rows.count
        Text(m.tr("Excluded \(missing) incomplete tubes. Metrics are centered and divided by sample SD. Axis percentages show explained variance.",
                  "有 \(missing) 管因数据不完整未纳入。指标经中心化并除以样本标准差，轴上百分比表示解释方差占比。")).supporting()
    }

    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:12) {
                Text(report.table).supporting()
                if let p = report.output.pca { pca(p) }
                if let pairs = report.output.pairs, !pairs.isEmpty { correlations(pairs) }
            }.padding(20).frame(maxWidth:.infinity,alignment:.leading)
        }
    }
}
