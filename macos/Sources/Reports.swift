import SwiftUI

private func number(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(0...2))) }

private extension Report {
    func channelLabel(_ name:String, _ index:Int, _ m:Workspace) -> String {
        guard var channel = m.frame?.channels.first(where:{$0.name == name}) else {return name}
        channel.compensated = result.compensatedChannels?[index]?.contains(name)
        return channel.label
    }
}

struct ReportView: View {
    @ObservedObject var m: Workspace
    let settings: AnalysisOptions
    private func settingsChanged(since saved: AnalysisOptions) -> Bool {
        guard saved.kind == .cycle, settings.kind == .cycle else { return saved != settings }
        // A saved cycle fit may also contain unrelated defaults such as cluster K.
        return saved.parent != settings.parent || Set(saved.indices) != Set(settings.indices)
            || saved.features != settings.features || saved.confirmed != settings.confirmed
            || saved.center != settings.center
    }
    private var details: String {
        switch m.panel {
        case .statistics:
            if let table = m.project.currentTable, table.waiting == true {
                return m.tr("Restore the missing population or select another one, then run the analysis.",
                            "请恢复原统计门或改选其他门，再运行统计。")
            }
            return m.tr("Compare intensity, spread, percentiles and population frequencies across tubes. Select one population or the entire gate tree.",
                        "选择一个群体或整棵门树，逐管比较荧光强度、离散度、百分位数和群体占比。")
        case .clusters:
            return m.tr("Pool the selected tubes and cluster in channel space. View FlowSOM or K-means profiles and the proportion of each cluster in every tube. No UMAP needed.",
                        "在选定的通道空间合并样本，运行 FlowSOM 或 K-means，查看各簇的特征和逐管占比。可独立于 UMAP 运行。")
        default:
            return m.tr("Choose a singlet population and its linear DNA area channel. This exploratory model expects a dominant G0/G1 peak and a second peak near twice its intensity.",
                        "选择单细胞群和线性 DNA 面积通道。探索性拟合要求 G0/G1 为主峰，第二个峰约在两倍强度处。")
        }
    }
    var body: some View {
        VStack(spacing:0) {
            if let report = m.report {
                if settingsChanged(since:report.options) {
                    Text(m.tr("Showing the saved result. Run again to save a separate result.","正在查看已保存的结果。再次运行将另存一份。"))
                        .foregroundStyle(.orange).padding(.top,12)
                }
                if m.panel == .statistics {
                    PopulationTable(m:m,report:report).padding(.horizontal,23).padding(.vertical,16)
                } else {
                ScrollView([.horizontal,.vertical]) {
                    ReportSheet(m:m,report:report).padding(18)
                }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
                }
            } else {
                Spacer()
                Image(systemName:m.panel == .cycle ? "waveform.path.ecg" : m.panel == .clusters ? "circle.grid.3x3" : "tablecells")
                    .font(.system(size:29)).foregroundStyle(Theme.green).padding(14)
                Text(m.name(m.panel)).font(.system(size:21,weight:.semibold))
                Text(details).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
                    .lineSpacing(4).frame(maxWidth:435).padding(15)
                Spacer()
            }
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
    }
}

struct ReportSheet: View {
    @ObservedObject var m: Workspace
    let report: Report
    private var opts: AnalysisOptions { report.options }
    private var result: AnalysisResult { report.result }
    private func sample(_ i: Int) -> String {
        (URL(fileURLWithPath:m.project.paths[i])).deletingPathExtension().lastPathComponent
    }
    private func name(_ i: Int) -> some View {
        Text(sample(i)).lineLimit(1).truncationMode(.middle).frame(width:190,alignment:.leading).help(sample(i))
    }
    private func cell(_ value: Double) -> some View {
        let color = value < 0 ? Color(red:0.18,green:0.42,blue:0.64) : Color(plotRGB:0x06685e)
        return Text(String(format:"%.2f",value)).monospacedDigit().frame(width:69,height:29)
            .foregroundStyle(abs(value) > 1.1 ? Color.white : Theme.ink)
            .background(color.opacity(min(1,abs(value)*0.58+0.05)),in:RoundedRectangle(cornerRadius:3))
    }
    private var clusters: some View {
        VStack(alignment:.leading,spacing:13) {
            Text(opts.standardize == false ? m.tr("Channel means","变换后通道均值") : m.tr("Channel profile · mean Z-score","通道特征 · 平均 Z 分数")).sectionHeading()
            Grid(alignment:.leading,horizontalSpacing:3,verticalSpacing:3) {
                GridRow {
                    Text(m.tr("Channel","通道")).frame(width:188,alignment:.leading)
                    ForEach(0..<opts.k,id:\.self){i in Text(opts.group(i)).frame(width:69)}
                }.foregroundStyle(Theme.muted)
                ForEach(opts.features.indices,id:\.self){ j in
                    GridRow {
                        Text(m.label(opts.features[j])).lineLimit(1).frame(width:188,alignment:.leading)
                        ForEach(result.profiles.indices,id:\.self){ i in cell(result.profiles[i][j]) }
                    }
                }
            }
            Text(m.tr("Count and % of selected population per tube","各管事件数与占所选父门比例")).sectionHeading().padding(.top,8)
            Grid(alignment:.leading,horizontalSpacing:3,verticalSpacing:8) {
                GridRow {
                    Text(m.tr("Sample","样本")).frame(width:188,alignment:.leading)
                    ForEach(0..<opts.k,id:\.self){i in Text(opts.group(i)).frame(width:69)}
                }.foregroundStyle(Theme.muted)
                ForEach(result.rows,id:\.index) { r in
                    GridRow {
                        name(r.index)
                        ForEach(0..<opts.k,id:\.self) { j in
                            let n = r.sizes![j]
                            VStack {
                                Text(n.formatted())
                                Text(r.count == 0 ? "—" : percent(100*Double(n)/Double(r.count))).supporting()
                            }.frame(width:69).monospacedDigit()
                        }
                    }
                }
            }
        }
    }
    private func cycle(_ f: DNAFit) -> some View {
        VStack(alignment:.leading,spacing:9) {
            HStack {
                name(f.index).fontWeight(.semibold)
                Spacer()
                Text(m.tr("Included","纳入") + "  \(f.included ?? 0) / \(f.total)").supporting()
            }
            if let bins = f.bins, let low = f.low, let high = f.high {
                Canvas {ctx,size in
                    let peak = max(Double(bins.max() ?? 1), f.fit?.max() ?? 1)
                    let width = size.width / CGFloat(bins.count)
                    for (i,bin) in bins.enumerated() {
                        let height = size.height*CGFloat(bin)/max(1,peak)
                        ctx.fill(Path(CGRect(x:CGFloat(i)*width,y:size.height-height,width:width,height:height)),with:.color(Theme.green.opacity(0.34)))
                    }
                    if let fit = f.fit {
                        var line = Path()
                        line.addLines(fit.enumerated().map { i,n in CGPoint(x:(CGFloat(i)+0.5)*width,y:size.height*(1-n/peak)) })
                        ctx.stroke(line,with:.color(Theme.ink),lineWidth:1.85)
                    }
                }.frame(height:148).border(Theme.border)
                HStack { Text(number(low)); Spacer(); Text(report.channelLabel(opts.features[0],f.index,m)+" · "+m.tr("Linear","线性")); Spacer(); Text(number(high)) }.supporting()
            }
            if let parts = f.fractions, let peaks = f.peaks, f.valid {
                HStack(spacing:24) {
                    ForEach(0..<3,id:\.self) { i in Text(["G0/G1","S","G2/M"][i]+"   "+percent(parts[i])).fontWeight(.semibold) }
                    Spacer()
                    Text(m.tr("Peaks","峰值")+"  \(number(peaks[0])) / \(number(peaks[1]))").supporting()
                }
            } else {
                Text(m.tr("Fit rejected. Check the channel, singlet gate, peak position and event count (≥300).",
                          "拟合未通过。请检查通道、单细胞门、峰位置与事件数（至少 300）。")).foregroundStyle(.orange)
            }
            Divider()
        }.frame(width:680)
    }
    var body: some View {
        VStack(alignment:.leading,spacing:15) {
            if opts.kind != .statistics { Text(m.name(opts.kind) + "   ·   " + m.gateLabel(opts.parent)).font(.system(size:17,weight:.semibold)) }
            switch opts.kind {
            case .clusters:
                Text("\(opts.method) · K = \(opts.k) · \(opts.indices.count) " + m.tr("tubes","管") + " · Seed \(opts.seed ?? 42) · \(opts.transform ?? "logicle")").supporting()
                clusters
            case .cycle:
                Text(m.tr("Exploratory DNA fit · Histogram and model · Percentages refer to the fitted interval",
                          "探索性 DNA 拟合 · 直方图与模型曲线 · 各期比例以拟合区间为范围")).supporting()
                ForEach(result.cycles,id:\.index) { f in cycle(f) }
            default:
                PopulationTable(m:m,report:report,printed:true)
            }
        }.font(.system(size:13)).foregroundStyle(Theme.ink)
    }
}

extension SummaryRow {
    func value(_ key: String, _ index: Int, reference:Int = 0) -> Double? {
        if missing == true { return nil }
        switch key {
        case "count": return Double(count)
        case "pctParent": return pctParent
        case "pctGrand": return pctGrand
        case "pctTotal": return pctTotal
        case "intersection": return comparison(reference).intersection.map(Double.init)
        case "pctReference": return comparison(reference).pctReference
        case "pctTarget": return comparison(reference).pctTarget
        default: break
        }
        guard count > 0 else { return nil }
        if key == "mean" { return means?[index] }
        if key == "median" { return medians?[index] }
        return metrics?[index][key] ?? nil
    }
}

struct PopulationTable: View {
    @ObservedObject var m: Workspace
    let report: Report
    var printed = false
    @State private var search = ""
    @State private var fullNames = false
    private var nameWidth: CGFloat { fullNames ? 218 : 132 }
    private var gateWidth: CGFloat { fullNames ? 152 : 102 }
    private var opts: AnalysisOptions { report.options }
    private var freq: Bool { opts.features.isEmpty }
    private var columns: [StatColumn] {
        report.result.statAxes == nil ? ["count","mean","median"].map{StatColumn(key:$0)} : opts.displayColumns
    }
    private func width(_ column:StatColumn) -> CGFloat {
        let text = column.title(m,opts) as NSString
        return max(82,min(265,text.size(withAttributes:[.font:NSFont.systemFont(ofSize:13,weight:.medium)]).width.rounded(.up)+8))
    }
    private func cell(_ value: String, width: CGFloat, right: Bool = false) -> some View {
        Text(value).lineLimit(1).truncationMode(.middle).frame(width:width,alignment:right ? .trailing : .leading).help(value)
    }
    @ViewBuilder private func nameCell(_ value:String, width:CGFloat, full:String? = nil) -> some View {
        if fullNames {
            Text(verbatim:full ?? value).lineLimit(nil).fixedSize(horizontal:false,vertical:true)
                .frame(width:width,alignment:.leading).textSelection(.enabled).padding(.vertical,6)
        } else {
            Text(verbatim:value).lineLimit(1).truncationMode(.middle)
                .frame(width:width,alignment:.leading).help(full ?? value)
        }
    }
    private var header: some View {
        HStack(spacing:12) {
            cell(m.tr("Sample","样本"),width:nameWidth)
            cell(m.tr("Population","群体"),width:gateWidth)
            cell(freq ? m.tr("Parent","父门") : m.tr("Channel","通道"),width:nameWidth)
            ForEach(columns,id:\.self) { c in cell(c.title(m,opts),width:width(c),right:true) }
        }.fontWeight(.medium).foregroundStyle(Theme.muted).frame(height:34).background(Theme.surface)
            .overlay(alignment:.bottom){Rectangle().fill(Theme.border).frame(height:1)}
    }
    @ViewBuilder private func entries(_ row: SummaryRow) -> some View {
        let file = URL(fileURLWithPath:m.project.paths[row.index]).lastPathComponent
        let tube = (file as NSString).deletingPathExtension
        let gate = m.gateLabel(row.gate ?? opts.parent)
        ForEach(0..<(freq ? 1 : opts.features.count),id:\.self) { j in
            let name = freq ? row.parentGate.map(m.gateLabel) ?? "—" : report.channelLabel(opts.features[j],row.index,m)
            if search.isEmpty || (file+" "+gate+" "+name).localizedCaseInsensitiveContains(search) {
                HStack(spacing:12) {
                    nameCell(tube,width:nameWidth,full:file)
                    nameCell(gate,width:gateWidth)
                    nameCell(name,width:nameWidth)
                    ForEach(columns,id:\.self) { c in
                        let absent = row.missing == true || (c.reference.map{row.comparison($0).refMissing == true} ?? false)
                        cell(absent ? m.tr("Missing","无此门") : (row.value(c.key,j,reference:c.reference ?? 0).map(number) ?? "—"),
                             width:width(c),right:true)
                    }
                }.frame(minHeight:printed ? 31 : 34)
                .background((freq ? row.index : j) % 2 == 0 ? Theme.surface : Theme.background.opacity(0.62))
            }
        }
    }
    private var bodyRows: some View {
        ForEach(report.result.rows.indices,id:\.self) { i in entries(report.result.rows[i]) }
    }
    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            Text((m.project.currentTable?.name ?? m.name(.statistics)) + "   ·   " + opts.statisticsTitle(m))
                .font(.system(size:17,weight:.semibold)).lineLimit(2)
            if !printed {
                HStack {
                    Text(m.tr("\(opts.indices.count) tubes · \(columns.count) statistics","\(opts.indices.count) 管 · \(columns.count) 项统计")).supporting()
                    Spacer()
                    Toggle(m.tr("Show full names","显示全名"),isOn:$fullNames)
                        .toggleStyle(.checkbox).fixedSize()
                        .help(m.tr("Wrap sample, population and channel names for reading and copying.",
                                   "样本、群体和通道全名换行显示，可选中复制。"))
                    SearchField(placeholder:m.tr("Filter rows","筛选样本、门或通道"),text:$search).frame(maxWidth:215)
                }
            }
            if columns.contains(where:{["graphGeoMean","mode"].contains($0.key)}) {
                Text(m.tr("¹ Graph space · 1,024 shared bins per channel. Mean and median use linear event values.",
                          "¹ 按通道共用 1,024 个图区间。均值、中位数按线性事件值计算。")).supporting()
            }
            if opts.usesReference {
                Text(m.tr("Gate percentages use the intersection. A dash indicates an undefined value.",
                          "自选门占比按交集数计算。分母为 0 时显示 —，缺门单独标注。")).supporting()
            }
            if printed {
                VStack(alignment:.leading,spacing:0) { header; bodyRows }
            } else {
                ScrollView([.horizontal,.vertical]) {
                    LazyVStack(alignment:.leading,spacing:0,pinnedViews:[.sectionHeaders]) {
                        Section { bodyRows } header: { header }
                    }
                }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
                Text(m.tr("CSV exports the current table. Excel exports the tables you select.",
                          "CSV 导出当前表，Excel 可勾选多张表。") + " " + m.statisticsExportNote)
                    .supporting().fixedSize(horizontal:false,vertical:true)
            }
        }.font(.system(size:printed ? 12 : 12.5)).monospacedDigit()
    }
}
