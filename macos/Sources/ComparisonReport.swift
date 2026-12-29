import SwiftUI
import UniformTypeIdentifiers

func comparisonNumber(_ value:Double?) -> String {
    guard let value else {return "—"}
    return String(format:"%.5g",value)
}

extension ComparisonData {
    func status(_ row:Tube,_ m:Workspace) -> String {
        switch row.missing {
        case .gate: return m.tr("Missing gate","缺目标门")
        case .reference: return m.tr("Missing reference","缺分母门")
        case .undefined: return m.tr("Undefined","无定义")
        case .duplicate: return m.tr("Duplicate file","重复文件")
        case nil: break
        }
        if row.group.isEmpty {return m.tr("Ungrouped","未分组")}
        if !selected.contains(row.group) {return m.tr("Excluded","未选择")}
        if row.subject.isEmpty {return m.tr("No ID","缺 ID")}
        if incomplete.contains(row.subject) {return m.tr("Unmatched","配对不全")}
        if conflict.contains(row.subject) {return m.tr("Shared ID","跨组重复 ID")}
        return m.tr("Eligible","有效")
    }

    func assumptions(_ m:Workspace) -> String {
        let multi = selected.count > 2
        if input.paired && input.rank {
            return (multi ? m.tr("Friedman (χ² approximation, cautious with small samples). ",
                                 "Friedman 使用 χ² 近似，小样本谨慎解释。") : "")
                + m.tr("Wilcoxon signed-rank assumes symmetric differences. Zero differences excluded.",
                       "Wilcoxon 符号秩检验要求配对差值分布对称，剔除零差值。")
        }
        if input.paired {
            return (multi ? m.tr("Repeated-measures ANOVA assumes sphericity. ","重复测量方差分析要求球形性。") : "")
                + m.tr("Paired t assumes approximately normal differences and independent subjects.",
                       "配对 t 检验要求差值近似正态、个体间独立。")
        }
        if input.rank {
            return (multi ? m.tr("Kruskal–Wallis uses a χ² approximation (prefer n ≥ 5 per group). ",
                                 "Kruskal–Wallis 使用 χ² 近似，建议各组 n ≥ 5。") : "")
                + m.tr("Mann–Whitney compares independent distributions. A location shift assumes similar shapes.",
                       "Mann–Whitney 比较独立组的分布。解释位置差异需分布形状相似。")
        }
        return (multi ? "Welch ANOVA · " : "") + m.tr("Welch t assumes independent, approximately normal observations. Variances may differ.",
                                                     "Welch t 检验要求独立、近似正态，允许方差不等。")
    }

    func note(_ m:Workspace) -> String {
        let included = rows.filter{selected.contains($0.group)}
        let missing = included.filter{$0.missing != nil}.count
        let blank = included.filter{$0.subject.isEmpty && $0.missing == nil}.count
        var parts = [m.tr("n = biological IDs","n 为有效生物学 ID 数"),
                     m.tr("\(merged) extra tubes averaged","合并 \(merged) 管技术重复"),
                     m.tr("\(missing) unavailable tubes","\(missing) 管缺失或重复"),
                     m.tr("\(blank) without ID","\(blank) 管缺 ID")]
        if input.paired {parts.append(m.tr("\(incomplete.count) incomplete IDs excluded","排除 \(incomplete.count) 个配对不全 ID"))}
        return parts.joined(separator:"  ·  ")
    }
}

extension GroupComparisonResult.Test {
    func methodName(_ m:Workspace) -> String {
        switch method {
        case "welchANOVA": return "Welch ANOVA (F)"
        case "repeated": return m.tr("Repeated measures (F)","重复测量 ANOVA (F)")
        case "friedman": return "Friedman (χ²)"
        case "kruskal": return "Kruskal–Wallis (H)"
        case "welchT": return "Welch t"
        case "pairedT": return m.tr("Paired t","配对 t")
        case "mannWhitney": return "Mann–Whitney U"
        default: return "Wilcoxon W (n = \(nonzero.map(String.init) ?? "—"))"
        }
    }
    func names(_ data:ComparisonData,_ m:Workspace) -> String {
        if let left, let right {return data.selected[left] + " / " + data.selected[right]}
        return m.tr("Overall","总体")
    }
    func problem(_ m:Workspace) -> String {
        switch issue {
        case "small": return m.tr("Need n ≥ 2 per group","各组需 n ≥ 2")
        case "constant": return m.tr("No usable variation","无有效变异")
        default: return ""
        }
    }
}

extension GroupComparisonResult {
    func report(_ data:ComparisonData,_ m:Workspace,_ table:String,_ title:String) -> String {
        let field = ComparisonData.field
        func num(_ v:Double?) -> String {v.map{String($0)} ?? ""}
        var lines = [[field(table),field(title)], [data.note(m)], [data.assumptions(m)],
                     [m.tr("Group","组别"),"n",m.tr("Mean","均值"),"SD","SEM","95% CI L","95% CI U",
                      "Q1",m.tr("Median","中位数"),"Q3"]]
        for (name,s) in zip(data.selected,summaries) {
            lines.append([field(name),String(s.n)] + [s.mean,s.sd,s.sem,s.low,s.high,s.q1,s.median,s.q3].map(num))
        }
        lines.append([])
        lines.append([m.tr("Comparison","比较"),m.tr("Test","检验"),m.tr("Statistic","统计量"),"P","Holm P",m.tr("Status","状态")])
        for t in tests {
            lines.append([field(t.names(data,m)),t.methodName(m),num(t.statistic),num(t.p),num(t.adjusted),t.problem(m)])
        }
        lines.append([])
        lines.append([m.tr("Group","组别"),"ID",m.tr("Tubes","管数"),m.tr("Biological mean","生物学重复均值")])
        for (name,group) in zip(data.selected,data.points) {
            for point in group {lines.append([field(name),field(point.subject),String(point.tubes),num(point.value)])}
        }
        lines.append([])
        lines.append([m.tr("Sample","样本"),m.tr("Group","组别"),"ID",m.tr("Value","数值"),m.tr("Status","状态")])
        for row in data.rows {
            lines.append([field(row.file),field(row.group),field(row.subject),num(row.value),data.status(row,m)])
        }
        return lines.map{$0.joined(separator:"\t")}.joined(separator:"\n")
    }
}

struct ComparisonOutput:View {
    @ObservedObject var m:Workspace
    let data:ComparisonData
    let title,table:String
    @Binding var plot:String
    @State private var result:GroupComparisonResult?
    @State private var finished:GroupComparisonInput?
    @State private var error:String?
    @State private var attempt = 0

    private func load() async {
        let request = data.input, bridge = m.bridge, token = bridge.ticket()
        do {
            try await Task.sleep(for:.milliseconds(130))
            let response:GroupComparisonResult = try await withCheckedThrowingContinuation { continuation in
                bridge.queue.async(execute:DispatchWorkItem {
                    continuation.resume(with:Result {
                        let raw = try bridge.compareGroups(request,token)
                        return try JSONDecoder().decode(GroupComparisonResult.self,from:raw)
                    })
                })
            }
            try Task.checkCancellation()
            guard response.summaries.map(\.n) == request.groups.map(\.count) else {throw Failure(m.tr("Invalid result","结果不匹配"))}
            result = response
            finished = request
            error = nil
            #if UITEST
            m.displayedComparison = response
            #endif
        } catch {
            if !Task.isCancelled {
                result = nil
                finished = request
                self.error = error.localizedDescription
            }
        }
    }
    private func save(_ text:String,_ file:String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.tabSeparatedText]
        panel.nameFieldStringValue = file + ".tsv"
        guard panel.runModal() == .OK, let url = panel.url else {return}
        do {try text.write(to:url,atomically:true,encoding:.utf8)}
        catch {m.failure = error.localizedDescription}
    }
    private func controls(_ report:GroupComparisonResult) -> some View {
        HStack(spacing:8) {
            Picker("",selection:$plot) {
                Text("SD").tag("sd")
                Text("SEM").tag("sem")
                Text("95% CI").tag("ci")
                Text(m.tr("Box","箱线")).tag("box")
            }.labelsHidden().pickerStyle(.segmented).fixedSize()
            Spacer()
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(data.wide(header:false),forType:.string)
                m.note = m.tr("Values copied for Prism","已复制 Prism 数值")
            } label:{Label(m.tr("Copy for Prism","复制到 Prism"),systemImage:"doc.on.doc")}
                .buttonStyle(ActionStyle()).help(m.tr("Paste into the first data cell of a Prism Column table. No headers.",
                                                        "粘贴到 Prism 列表的第一个数据格，复制内容不含表头。"))
            Menu(m.tr("Export","导出")) {
                Button(m.tr("Prism table with headers","Prism 宽表（含表头）")) {save(data.wide(header:true),"Prism")}
                Button(m.tr("Report & replicate details","报告与重复明细")) {save(report.report(data,m,table,title),"Comparison")}
            }.fixedSize()
        }
    }
    private func figures(_ report:GroupComparisonResult) -> some View {
        let width = max(420,CGFloat(data.selected.count)*118+75)
        return ScrollView(.horizontal) {
            VStack(alignment:.leading,spacing:8) {
                ComparisonChart(data:data,report:report,plot:plot,palette:m.project.groupPalette)
                    .frame(minWidth:width).frame(height:235)
                Grid(alignment:.trailing,horizontalSpacing:18,verticalSpacing:8) {
                    GridRow {
                        Text(m.tr("Group","组别")).gridColumnAlignment(.leading)
                        Text("n")
                        Text(m.tr("Mean","均值"))
                        Text("SD")
                        Text("SEM")
                        Text("95% CI")
                        Text(m.tr("Median","中位数"))
                    }.supporting()
                    ForEach(data.selected.indices,id:\.self) { i in
                        let s = report.summaries[i]
                        GridRow {
                            Text(data.selected[i]).lineLimit(1).help(data.selected[i])
                            Text(String(s.n))
                            Text(comparisonNumber(s.mean))
                            Text(comparisonNumber(s.sd))
                            Text(comparisonNumber(s.sem))
                            Text(s.low == nil ? "—" : comparisonNumber(s.low) + " … " + comparisonNumber(s.high))
                            Text(comparisonNumber(s.median))
                        }
                    }
                }.monospacedDigit().textSelection(.enabled)
            }.containerRelativeFrame(.horizontal) { length,_ in max(length,width) }
        }
    }
    private func inference(_ report:GroupComparisonResult) -> some View {
        ScrollView(.horizontal) {
            Grid(alignment:.trailing,horizontalSpacing:18,verticalSpacing:8) {
                GridRow {
                    Text(m.tr("Comparison","比较")).gridColumnAlignment(.leading)
                    Text(m.tr("Test","检验")).gridColumnAlignment(.leading)
                    Text(m.tr("Statistic","统计量"))
                    Text("P")
                    if data.selected.count > 2 {Text("Holm P")}
                    Text("")
                }.supporting()
                ForEach(report.tests.indices,id:\.self) { i in
                    let test = report.tests[i]
                    GridRow {
                        Text(test.names(data,m))
                        Text(test.methodName(m))
                        Text(comparisonNumber(test.statistic))
                        Text(comparisonNumber(test.p))
                        if data.selected.count > 2 {Text(comparisonNumber(test.adjusted))}
                        Text(test.problem(m)).foregroundStyle(.orange)
                    }
                }
            }.monospacedDigit().textSelection(.enabled)
        }
    }
    var body:some View {
        Group {
            if finished == data.input, let result {
                ScrollView {
                    VStack(alignment:.leading,spacing:12) {
                        controls(result)
                        Text(data.note(m)).supporting()
                        figures(result)
                        Text(plot == "box" ? m.tr("Median · Q1–Q3 · whiskers to observations within 1.5 IQR.",
                                                 "中位数 · 第 1 至第 3 四分位数 · 须线到 1.5 倍四分位距内最远观测值。")
                            : m.tr("Points show biological means. 95% CI uses Student’s t. No error bar for n < 2.",
                                   "每点为生物学重复均值。95% CI 用 t 分布计算，n < 2 时无误差线。")).supporting()
                        Divider()
                        inference(result)
                        Text(m.tr("Two-sided pairwise tests. Holm adjusts all pairs within this measurement only.",
                                  "两两比较为双侧检验。Holm 仅校正当前指标内的全部组对。")).supporting()
                    }.padding(18)
                }
            } else if finished == data.input, let error {
                VStack {
                    Text(error).supporting()
                    Button(m.tr("Retry","重试")) {finished = nil; attempt += 1}
                }
            } else {
                ProgressView(m.tr("Calculating","正在计算")).controlSize(.small)
            }
        }.frame(maxWidth:.infinity,maxHeight:.infinity).task(id:data.input) {await load()}.id(attempt)
        .onChange(of:m.analysisExportRequest) {
            if finished == data.input, let result { save(result.report(data,m,table,title),"Comparison") }
        }
    }
}
