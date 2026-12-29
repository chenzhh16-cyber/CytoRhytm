import SwiftUI
import UniformTypeIdentifiers

private struct DyeTemplate: Codable, Equatable {
    let center, ratio: Double
    let last: Int
    func peak(_ i: Int) -> Double { center / pow(ratio, Double(i)) }
}

private struct DyeRequest: Encodable {
    let indices: [Int]
    let parent, channel: String
    let template: DyeTemplate?
    let confirmed: Bool
}

private struct DyeMetrics: Decodable {
    let counts: [Int]
    let percentages, precursors: [Double]
    let percentDivided, divisionIndex, expansionIndex: Double
    let proliferationIndex: Double?
}

private struct DyeRow: Decodable {
    let index, total, positive: Int
    let included: Int?
    let borderPercent, low, high: Double?
    let bins: [Int]?
    let suggestion: DyeTemplate?
    let metrics: DyeMetrics?
    let reason: String?

    func issue(_ m: Workspace) -> String {
        switch reason {
        case "missing": return m.tr("Gate unavailable on this sample.", "此样本没有该门。")
        case "empty": return m.tr("No events in this gate.", "门内没有事件。")
        case "few": return m.tr("Fewer than 300 events in this gate.", "门内事件不足 300 个。")
        case "nonfinite": return m.tr("Signal contains nonfinite values.", "信号含非有限值。")
        case "positive": return m.tr("Need ≥300 positive events and ≥95% positive signal.", "正信号需至少 300 个，且占门内事件的 95% 以上。")
        case "saturation": return m.tr("Over 2% at the acquisition ceiling. Check saturation.", "超过 2% 的事件达到采集上限，请检查饱和。")
        case "ambiguous": return m.tr("No clear series. Set G0 manually from a control.", "峰序列不清晰，请根据对照手动定位 G0。")
        case "coverage": return m.tr("Need ≥300 assigned events and ≥95% gate coverage. Check G0 and the final generation.", "纳入事件需至少 300 个且覆盖门内 95% 以上，请检查 G0 和末代。")
        case "outside": return m.tr("Events beyond the peak series. Check G0 and the final generation.", "峰列外仍有明显信号，请检查 G0 和末代。")
        case "offset": return m.tr("Peak centers do not match. Check G0 and spacing.", "峰中心偏离，请检查 G0 和峰间距。")
        case "overlap": return m.tr("Peaks too broad or overlapping for reliable assignment.", "峰过宽或重叠，无法可靠区分代次。")
        case "weak": return m.tr("Too few events near divided peaks to distinguish from G0 tails.", "分裂峰中心附近的事件不足，无法排除 G0 拖尾。")
        default: return m.tr("Cannot classify this sample.", "无法分析该样本。")
        }
    }
}

private struct DyeReport: Decodable {
    let rows: [DyeRow]

    func csv(_ samples: [Sample], _ input: DyeRequest, _ peaks: DyeTemplate, _ mode: String) -> Data {
        func quote(_ value: String) -> String {
            "\"" + spreadsheetLabel(value).replacingOccurrences(of:"\"",with:"\"\"") + "\""
        }
        func number(_ value: Double?) -> String { value.map { String($0) } ?? "" }
        var data = Data()
        func line(_ fields: [String]) { data.append(contentsOf:(fields.joined(separator:",") + "\r\n").utf8) }
        line(["sample","sha256","gate","channel","compensation_mode","method","g0","peak_ratio","last_generation",
              "status","gate_events","positive_events","assigned_events","border_percent",
              "percent_divided","division_index","proliferation_index","expansion_index",
              "generation","peak_center","events","percent_assigned","precursor_equivalents"])
        for row in rows {
            let sample = samples[row.index]
            let common = [quote(sample.file),sample.sha,quote(input.parent),quote(input.channel),quote(mode),
                          "log_midpoint_v1",String(peaks.center),String(peaks.ratio),String(peaks.last),
                          row.reason ?? "ok",row.reason == "missing" ? "" : String(row.total),
                          row.reason == "missing" ? "" : String(row.positive),row.included.map(String.init) ?? "",
                          number(row.borderPercent)]
            guard let values = row.metrics else {
                line(common + Array(repeating:"",count:9))
                continue
            }
            let summary = [number(values.percentDivided),number(values.divisionIndex),
                           number(values.proliferationIndex),number(values.expansionIndex)]
            for i in values.counts.indices {
                let generation = [String(i),number(peaks.peak(i)),String(values.counts[i]),
                                  number(values.percentages[i]),number(values.precursors[i])]
                line(common + summary + generation)
            }
        }
        return data
    }
}

private struct DyeHistogram: View {
    let row: DyeRow
    let peaks: DyeTemplate?
    let change: (Int, Double) -> Void
    @State private var drag: (generation: Int, domain: ClosedRange<Double>)?

    private var domain: ClosedRange<Double> {
        if let drag { return drag.domain }
        let low = row.low ?? 0, high = row.high ?? 1
        guard let peaks else { return low...high }
        return min(low, log2(peaks.peak(peaks.last)) - 0.7)...max(high,log2(peaks.center) + 0.7)
    }

    var body: some View {
        GeometryReader { proxy in
            let range = domain
            let span = range.upperBound - range.lowerBound
            let width = max(1, proxy.size.width - 34)
            Canvas { context, size in
                guard let bins = row.bins, let low = row.low, let high = row.high else { return }
                let bottom = size.height - 23
                let height = max(1, bottom - 28)
                let maxCount = max(1, bins.max() ?? 0)
                func x(_ value: Double) -> CGFloat { 17 + width * (value - range.lowerBound) / span }
                func line(_ a: CGPoint, _ b: CGPoint, _ color: Color, dash: [CGFloat] = []) {
                    var path = Path()
                    path.move(to:a)
                    path.addLine(to:b)
                    context.stroke(path,with:.color(color),style:StrokeStyle(lineWidth:1,dash:dash))
                }
                for step in 0...3 {
                    let y = bottom - CGFloat(step) * height / 3
                    line(CGPoint(x:17,y:y),CGPoint(x:width+17,y:y),Theme.grid)
                }
                let dx = (x(high) - x(low)) / Double(bins.count)
                var histogram = Path()
                histogram.move(to:CGPoint(x:x(low),y:bottom))
                for (i,count) in bins.enumerated() {
                    let y = bottom - Double(count) * height / Double(maxCount)
                    let start = x(low) + Double(i) * dx
                    histogram.addLine(to:CGPoint(x:start,y:y))
                    histogram.addLine(to:CGPoint(x:start+dx,y:y))
                }
                histogram.addLine(to:CGPoint(x:x(high),y:bottom))
                context.fill(histogram,with:.color(Theme.green.opacity(0.15)))
                context.stroke(histogram,with:.color(Theme.green),lineWidth:1.3)
                let stride = max(1, Int(ceil(span / max(1, width / 86))))
                for tick in Swift.stride(from:Int(ceil(range.lowerBound)),through:Int(floor(range.upperBound)),by:stride) {
                    let label = String(format:"%.4g", exp2(Double(tick)))
                    context.draw(Text(label).font(.caption).foregroundColor(Theme.muted), at:CGPoint(x:x(Double(tick)),y:bottom+13))
                }
                if let peaks {
                    for i in 0...peaks.last {
                        let position = x(log2(peaks.peak(i)))
                        let color = i == 0 ? Theme.green : Color.indigo
                        line(CGPoint(x:position,y:21),CGPoint(x:position,y:bottom),color)
                        context.draw(Text("G\(i)").font(.caption.bold()).foregroundColor(color),at:CGPoint(x:position,y:10))
                        context.fill(Path(ellipseIn:CGRect(x:position-3,y:18,width:6,height:6)),with:.color(color))
                    }
                    for i in 0...(peaks.last+1) {
                        let boundary = x(log2(peaks.center) - (Double(i)-0.5) * log2(peaks.ratio))
                        line(CGPoint(x:boundary,y:27),CGPoint(x:boundary,y:bottom),Theme.muted.opacity(0.52),dash:[3,4])
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance:0).onChanged { value in
                func logValue(_ x: CGFloat) -> Double {
                    range.lowerBound + min(1,max(0,(x-17)/width)) * span
                }
                let generation: Int
                if let drag { generation = drag.generation }
                else {
                    if let peaks {
                        let start = (log2(peaks.center) - logValue(value.startLocation.x)) / log2(peaks.ratio)
                        generation = max(0, min(peaks.last, Int(start.rounded())))
                    } else { generation = 0 }
                    drag = (generation,range)
                }
                change(generation,exp2(logValue(value.location.x)))
            }.onEnded { _ in drag = nil })
        }
        .padding(.horizontal,6)
    }
}

struct ProliferationWorkbench: View {
    @ObservedObject var m: Workspace
    let frame: Frame
    @State private var channel = ""
    @State private var parent = "All"
    @State private var selected = 0
    @State private var center = ""
    @State private var ratio = "2"
    @State private var last = 4
    @State private var request = UUID()
    @State private var report: DyeReport?
    @State private var source: Project?
    @State private var input: DyeRequest?
    @State private var details = false

    private var channels: [Channel] { frame.channels.filter { $0.role == "signal" } }
    private var ready: Bool {
        frame.samples.indices.contains(selected) && channels.contains { $0.name == channel }
            && !m.importing && !frame.hasPendingSamples
    }
    private var template: DyeTemplate? {
        guard let c = Double(center), (1e-100...1e100).contains(c),
              let r = Double(ratio), (1.7...2.3).contains(r) else { return nil }
        return DyeTemplate(center:c,ratio:r,last:last)
    }
    private var current: Bool {
        guard let input, input.confirmed, let report, !report.rows.isEmpty else { return false }
        return source == m.project && input.channel == channel && input.parent == parent && input.template == template
    }
    private func reset() {
        selected = m.project.selected
        parent = m.project.focus
        let dye = channels.first { item in
            ["CFSE","CellTrace","CTV","eFluor 670","Cell Trace"].contains { item.label.localizedCaseInsensitiveContains($0) }
        }
        channel = dye?.name ?? channels.first(where: { $0.name == m.project.x })?.name ?? channels.first?.name ?? ""
        clear()
    }
    private func clear() {
        request = UUID()
        report = nil
        input = nil
        source = nil
        center = ""
        last = 4
        ratio = "2"
    }
    private func edit<T>(_ binding: Binding<T>) -> Binding<T> {
        Binding(get:{binding.wrappedValue},set:{ value in
            request = UUID()
            input = nil
            binding.wrappedValue = value
        })
    }
    private func adjust(_ generation: Int, _ value: Double) {
        request = UUID()
        input = nil
        if generation == 0 {
            center = String(format:"%.7g",value)
        } else if let peaks = template {
            let r = pow(peaks.center / value, 1 / Double(generation))
            ratio = String(format:"%.5g",max(1.7,min(2.3,r)))
        }
    }
    private func run(preview: Bool = false, batch: Bool = false) {
        guard ready, preview || template != nil else { return }
        let options = DyeRequest(indices:batch ? Array(frame.samples.indices) : [selected],
                                 parent:parent,channel:channel,template:preview ? nil : template,confirmed:!preview)
        let token = UUID(), original = m.project
        request = token
        m.runTool("proliferation",options) { (result: DyeReport) in
            guard token == request, original == m.project, options.parent == parent, options.channel == channel,
                  result.rows.map(\.index) == options.indices else { return }
            if preview {
                let suggestion = result.rows.first?.suggestion
                center = suggestion.map { String(format:"%.7g",$0.center) } ?? ""
                ratio = suggestion.map { String(format:"%.5g",$0.ratio) } ?? "2"
                last = suggestion?.last ?? 4
            }
            source = original
            input = options
            report = result
        }
    }
    private func export() {
        guard current, let report, let input, let template, let source else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "CytoRhytm-proliferation.csv"
        let token = request
        guard panel.runModal() == .OK, let url = panel.url, current, request == token, m.project == source else { return }
        let samples = frame.samples
        m.calculate(.export(UUID()),m.tr("Exporting CSV","正在导出 CSV")) { _,_ in
            try report.csv(samples,input,template,source.mode).write(to:url,options:.atomic)
        } apply: { _ in
            m.exportURL = url
            m.note = m.tr("CSV saved","CSV 已保存")
        }
    }

    private var methodology: some View {
        VStack(alignment:.leading,spacing:9) {
            Text(m.tr("Resolved dye peaks","分辨清晰的染料峰")).sectionHeading()
            Text(m.tr("Use viable singlets with little background and comparable staining and gain. Verify the brightest supported peak against an undivided control. Single peaks cannot identify G0. Batch mode shares all peak positions.",
                      "选择活单细胞，确认背景低、染色和增益可比。自动建议取有足够事件支持的最亮峰，请用未分裂对照核实。仅凭单峰无法确定 G0。批量分析共用整组峰位。"))
            Text(m.tr("On the corrected linear channel, centers are G0 / ratioⁱ. Dashed lines mark log midpoints. Events outside the outer half steps and nonpositive events are excluded. Generation percentages use assigned events.",
                      "使用校正后线性信号，峰位为 G0 / 峰比ⁱ。虚线是对数中点，首尾各延伸半个峰距。排除范围外和非正事件，各代比例以纳入事件为分母。"))
            Text(m.tr("Assume binary division and equal recovery. For counts Nᵢ, Pᵢ = Nᵢ / 2ⁱ, P = ΣPᵢ, D = P − P₀, S = ΣiPᵢ. Percent Divided = 100D/P, DI = S/P, PI = S/D (undefined at D = 0), EI = ΣNᵢ/P.",
                      "假设二分裂且各代回收率相同。事件数 Nᵢ 折算为前体数 Pᵢ = Nᵢ / 2ⁱ，P = ΣPᵢ，D = P − P₀，S = ΣiPᵢ。分裂前体占比 = 100D/P，分裂指数 = S/P，增殖指数 = S/D（D 为 0 时无定义），扩增指数 = ΣNᵢ/P。"))
            Text(m.tr("QC rules","拒绝条件")).sectionHeading()
            Text(m.tr("Require ≥300 assigned and ≥95% coverage. Reject >2% at the acquisition ceiling, ≥1% and ≥10 events beyond the outer peaks by >0.75 steps, or >10% of assignments >0.38 steps from center. If any divisions are detected, require ≥10 events within ±0.24 steps of divided peaks. For generations with ≥10 events and ≥0.5%, require median offset ≤0.14 steps and ≥68% within ±0.24 steps.",
                      "纳入至少 300 个且覆盖 ≥95%。达到采集上限 >2%、超出首末峰 0.75 个峰距的事件 ≥1% 且 ≥10 个，或偏离中心超过 0.38 个峰距的事件占纳入数 >10% 时拒绝。如检出分裂，分裂峰中心 ±0.24 个峰距内需至少 10 个事件。事件 ≥10 个且占比 ≥0.5% 的代次，中位数偏移须 ≤0.14 个峰距，至少 68% 位于中心 ±0.24 个峰距。"))
        }.font(.system(size:12)).fixedSize(horizontal:false,vertical:true).padding(18).frame(width:445)
    }

    private var header: some View {
        HStack(spacing:12) {
            Text(m.tr("Proliferation","细胞增殖")).sectionHeading()
            Button { details.toggle() } label: { Image(systemName:"info.circle") }
                .buttonStyle(.plain).foregroundStyle(Theme.green)
                .help(m.tr("Assumptions and QC rules","分析假设与拒绝条件"))
                .popover(isPresented:$details) { methodology }
            Divider().frame(height:18)
            Picker(m.tr("Gate","门"),selection:$parent) {
                ForEach(m.project.orderedTree(),id:\.0) { item in
                    Text(String(repeating:"  ",count:item.1) + m.gateLabel(item.0)).tag(item.0)
                }
            }.frame(maxWidth:230)
            Picker(m.tr("Dye","染料"),selection:$channel) {
                ForEach(channels) { Text($0.label).tag($0.name) }
            }.frame(maxWidth:300)
            Spacer(minLength:0)
            Button(action:export) {
                Label(m.tr("Export CSV","导出 CSV") + (current ? " · \(report?.rows.count ?? 0)" : ""),systemImage:"square.and.arrow.up")
            }.buttonStyle(ActionStyle()).disabled(!current).fixedSize()
        }.padding(.horizontal,18).frame(height:51)
    }

    private var samples: some View {
        let rows = current ? report?.rows ?? [] : []
        let byIndex = Dictionary(uniqueKeysWithValues:rows.map { ($0.index,$0) })
        return VStack(alignment:.leading,spacing:6) {
            HStack {
                Text(m.tr("Samples","样本")).sectionHeading()
                Spacer()
                if rows.isEmpty { Text(frame.samples.count.formatted()).supporting() }
                else { Text(m.tr("Passed","通过") + " \(rows.filter { $0.metrics != nil }.count)/\(rows.count)").supporting() }
            }.padding(.horizontal,8)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing:2) {
                        ForEach(frame.samples.indices,id:\.self) { i in
                            Button {
                                if selected != i {
                                    selected = i
                                    request = UUID()
                                    if report?.rows.count == 1 {
                                        report = nil
                                        input = nil
                                        source = nil
                                    }
                                }
                            } label: {
                                HStack {
                                    Text(frame.samples[i].label).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    if let row = byIndex[i] {
                                        if let metrics = row.metrics {
                                            Text(percent(metrics.percentDivided)).monospacedDigit().font(.caption)
                                                .help(m.tr("Percent Divided","分裂前体占比"))
                                        } else {
                                            Image(systemName:"exclamationmark.triangle").foregroundStyle(.orange).help(row.issue(m))
                                        }
                                    }
                                }.foregroundStyle(selected == i ? Theme.green : Theme.ink)
                                    .padding(.horizontal,8).frame(height:29)
                                    .background(selected == i ? Theme.pale : .clear,in:RoundedRectangle(cornerRadius:6))
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain).id(i).help(frame.samples[i].file)
                        }
                    }
                }.onChange(of:selected,initial:true) { _,i in proxy.scrollTo(i) }
            }
        }.frame(minHeight:95)
    }

    private var settings: some View {
        VStack(alignment:.leading,spacing:10) {
            samples
            Divider()
            HStack {
                Text(m.tr("Peak positions","峰位设置")).sectionHeading()
                Spacer()
                Button(m.tr("Suggest peaks","自动建议"),action:{run(preview:true)})
                    .disabled(!ready).help(m.tr("Replace settings using this sample","按所选样本重新建议整组峰位"))
            }
            HStack {
                Text("G0")
                TextField(m.tr("Intensity","强度"),text:edit($center)).frame(width:86)
                Spacer()
                Text(m.tr("Ratio","峰比"))
                TextField("2",text:edit($ratio)).frame(width:60)
            }.monospacedDigit()
            Stepper(value:edit($last),in:0...10) {
                HStack {
                    Text(m.tr("Last generation","末代"))
                    Spacer()
                    Text("G\(last)").monospacedDigit()
                }
            }
            Text(m.tr("Check live singlets and G0 against an undivided control. All samples use the same peaks.",
                      "请确认活单细胞门，并用未分裂对照核实 G0。批量分析共用峰位。"))
                .supporting().fixedSize(horizontal:false,vertical:true)
            if template == nil && (!center.isEmpty || ratio != "2") {
                Text(m.tr("G0 > 0 · Ratio 1.7–2.3","G0 > 0 · 峰比 1.7–2.3")).font(.caption).foregroundStyle(.orange)
            }
            HStack(spacing:7) {
                Button(m.tr("Confirm & run","确认并计算")) { run() }.buttonStyle(ActionStyle(primary:true))
                Button(m.tr("Run all","批量计算")) { run(batch:true) }.buttonStyle(ActionStyle())
                    .disabled(frame.samples.count < 2)
                    .help(m.tr("Confirm G0 and apply to all samples","确认 G0 并应用于全部样本"))
            }.disabled(!ready || template == nil)
        }.padding(14).workbenchRail()
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment:.leading,spacing:4) {
            Text(title).supporting()
            Text(value).font(.system(size:20,weight:.medium)).monospacedDigit().foregroundStyle(Theme.green)
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    private func results(_ values: DyeMetrics, _ peaks: DyeTemplate) -> some View {
        VStack(alignment:.leading,spacing:7) {
            HStack {
                metric(m.tr("Percent Divided","分裂前体占比"),percent(values.percentDivided))
                metric(m.tr("Division Index","分裂指数"),String(format:"%.3f",values.divisionIndex))
                metric(m.tr("Proliferation Index","增殖指数"),values.proliferationIndex.map { String(format:"%.3f",$0) } ?? "—")
                metric(m.tr("Expansion Index","扩增指数"),String(format:"%.3f",values.expansionIndex))
            }.padding(.bottom,7)
            HStack {
                Text(m.tr("Generation","代次")).frame(width:80,alignment:.leading)
                Text(m.tr("Peak","峰位")).frame(width:94,alignment:.trailing)
                Text(m.tr("Events","事件数")).frame(width:92,alignment:.trailing)
                Text(m.tr("Precursors","前体数")).frame(width:102,alignment:.trailing)
                Spacer()
                Text(m.tr("% assigned","占纳入事件比例"))
            }.supporting()
            Divider()
            ForEach(values.counts.indices,id:\.self) { i in
                HStack {
                    Text("G\(i)").frame(width:80,alignment:.leading)
                    Text(String(format:"%.5g",peaks.peak(i))).frame(width:94,alignment:.trailing)
                    Text(values.counts[i].formatted()).frame(width:92,alignment:.trailing)
                    Text(String(format:"%.2f",values.precursors[i])).frame(width:102,alignment:.trailing)
                    GeometryReader { geo in
                        Capsule().fill(Theme.background).overlay(alignment:.leading) {
                            Capsule().fill(i == 0 ? Theme.green : Color.indigo)
                                .frame(width:geo.size.width * values.percentages[i]/100)
                        }
                    }.frame(height:7).padding(.leading,15)
                    Text(percent(values.percentages[i])).frame(width:72,alignment:.trailing)
                }.monospacedDigit()
            }
        }
    }

    private func prompt(_ title: String, _ message: String) -> some View {
        VStack(spacing:10) {
            Image(systemName:"chart.bar.xaxis").font(.title).foregroundStyle(Theme.green)
            Text(title).sectionHeading()
            Text(message).supporting().multilineTextAlignment(.center).frame(maxWidth:410)
        }.canvasPane()
    }

    private func display(_ row: DyeRow) -> some View {
        VStack(alignment:.leading,spacing:9) {
            HStack {
                Text(frame.samples[selected].label).sectionHeading().lineLimit(1).truncationMode(.middle)
                Spacer()
                if row.reason != "missing" {
                    Text(m.tr("Gate","门内") + " \(row.total.formatted())").supporting()
                    Text(m.tr("Positive","正信号") + " \(row.positive.formatted())").supporting()
                }
                if current, let count = row.included {
                    Text(m.tr("Assigned","纳入") + " \(count.formatted())").supporting()
                }
            }.monospacedDigit()
            if let bins = row.bins {
                HStack {
                    Text(m.tr("Events/bin","每区间事件数") + " ≤ \(bins.max() ?? 0)")
                    Spacer()
                    Text(channel + m.tr(" · log₂ axis"," · log₂ 轴"))
                }.supporting()
                DyeHistogram(row:row,peaks:template,change:adjust).frame(height:183).id(row.index)
                Text(m.tr("Drag G0 to shift the series or a later peak to adjust spacing. Dashed lines mark boundaries.",
                          "拖动 G0 平移峰列，拖动后续峰调整峰距。虚线表示代次边界。")).supporting()
            }
            Divider()
            if current, let metrics = row.metrics, let peaks = template {
                results(metrics,peaks)
            } else if (current || input?.confirmed == false), row.reason != nil {
                Label(row.issue(m),systemImage:"exclamationmark.triangle").foregroundStyle(.orange)
                    .fixedSize(horizontal:false,vertical:true)
            } else if input?.confirmed == false && last == 0 {
                Text(m.tr("A single peak cannot establish G0. Check the control and increase the last generation before analyzing divided samples.",
                          "单峰无法确定 G0。请用未分裂对照核实峰位，分析分裂样本前调高末代。")).foregroundStyle(Theme.green)
            } else if input?.confirmed == false {
                Text(m.tr("Suggestion only. Verify G0 and the final generation before confirming.",
                          "当前为自动建议，确认计算前请核实 G0 和末代。")).foregroundStyle(Theme.green)
            } else {
                Text(m.tr("Settings changed. Confirm again to update results and export.",
                          "峰位已更改，请重新确认计算后再导出。")).supporting()
            }
        }.padding(20)
    }

    @ViewBuilder private var bodyPane: some View {
        if frame.samples.isEmpty || channels.isEmpty {
            prompt(m.tr("No dye channel","缺少染料通道"),m.tr("Open samples with a proliferation dye signal.","请打开含增殖染料通道的样本。"))
        } else if source == m.project, let row = report?.rows.first(where: { $0.index == selected }) {
            ScrollView { display(row) }
        } else if ready {
            VStack(spacing:12) {
                Text(frame.samples[selected].label).sectionHeading().lineLimit(1).truncationMode(.middle)
                Text(m.tr("Select the dye and live singlet gate. Start with a control or enter a known G0 intensity.",
                          "选择染料通道和活单细胞门，从对照样本开始，或输入已知 G0 强度。"))
                    .supporting().multilineTextAlignment(.center).frame(maxWidth:385)
                Button(m.tr("Suggest peaks","自动建议峰位")) { run(preview:true) }.buttonStyle(ActionStyle(primary:true))
            }.padding(20).canvasPane()
        } else {
            prompt(m.tr("Waiting for samples","等待样本"),m.tr("Complete import and gate evaluation first.","请等待导入和门控计算完成。"))
        }
    }

    var body: some View {
        VStack(spacing:0) {
            header
            Divider()
            HStack(spacing:0) {
                settings
                bodyPane.canvasPane()
            }
        }
        .onChange(of:m.project,initial:true) { _,_ in reset() }
        .onChange(of:m.analysisExportRequest) { if m.panel == .proliferation && current { export() } }
        .onChange(of:channel) { _,_ in clear() }
        .onChange(of:parent) { _,_ in clear() }
    }
}
