import SwiftUI
import UniformTypeIdentifiers

struct PhenotypeHeatmap {
    let medians, percentiles:[[Double]]
    // Same cofactor as the desktop Asinh axis (engine/desktop.py).
    static let cofactor = 150.0

    // The reference population is always the full run, including when the
    // table is filtered to a tube or only selected rows are exported.
    func colors(_ settings:HeatmapSettings, markers:[String]) -> [[Double]] {
        if settings.scale == .percentile {return percentiles}
        let floors = markers.map { settings.scale == .background ? settings.thresholds[$0] ?? 0 : 0 }
        var maxima = [Double](repeating:0,count:markers.count)
        var values = medians
        for j in values.indices {
            for i in values[j].indices {
                let delta = medians[j][i] - floors[i]
                let signal = asinh(max(0,delta) / Self.cofactor)
                maxima[i] = max(maxima[i],signal)
                values[j][i] = signal
            }
        }
        for j in values.indices {
            for i in values[j].indices where maxima[i] > 0 {
                values[j][i] /= maxima[i]
            }
        }
        return values
    }

    enum Metric {
        case linear, colors
        func name(_ scale:HeatmapSettings.Scale) -> String {
            if self == .linear {return "pooled_linear_median"}
            switch scale {
            case .relative: return "pooled_median_asinh150_by_marker"
            case .percentile: return "pooled_scaled_median_p01_p99"
            case .background: return "pooled_median_threshold_asinh150_by_marker"
            }
        }
    }
    func table(_ metric:Metric, run:ClusterRun, headers:[String], groups:[Int], csv:Bool) -> String {
        let markers = run.options.markers ?? run.options.features
        let settings = run.heatmap
        let matrix = metric == .linear ? medians : colors(settings,markers:markers)
        let sep = csv ? "," : "\t"
        let titles = zip(headers,markers).map { name,marker -> String in
            var safe = spreadsheetLabel(name)
            if metric == .colors && settings.scale == .background {
                safe += " [threshold=" + String(settings.thresholds[marker] ?? 0) + "]"
            }
            if csv {return "\"" + safe.replacingOccurrences(of:"\"",with:"\"\"") + "\""}
            return safe.components(separatedBy:.newlines.union(.init(charactersIn:"\t"))).joined(separator:" ")
        }
        var rows = [(["group · "+metric.name(settings.scale)]+titles).joined(separator:sep)]
        for j in groups {
            let values = matrix.indices.contains(j) ? matrix[j] : []
            let cells = headers.indices.map{values.indices.contains($0) ? String(values[$0]) : ""}
            rows.append(([run.options.group(j)]+cells).joined(separator:sep))
        }
        return rows.joined(separator:"\n") + "\n"
    }
}

extension Workspace {
    @MainActor func copyHeatmap(_ table:String) {
        #if UITEST
        let board = heatmapPasteboard
        #else
        let board = NSPasteboard.general
        #endif
        board.clearContents()
        if board.setString(table,forType:.string) {
            exportURL = nil
            note = tr("Heatmap copied","已复制热图数据")
        } else {failure = tr("Could not copy heatmap","无法复制热图数据")}
    }
    @MainActor func exportHeatmap(_ table:String, name:String) {
        let dialog = NSSavePanel()
        dialog.allowedContentTypes = [.commaSeparatedText]
        dialog.nameFieldStringValue = "CytoRhytm-\(name).csv"
        guard dialog.runModal() == .OK, let url = dialog.url else {return}
        do {
            try Data(("\u{FEFF}"+table).utf8).write(to:url,options:.atomic)
            exportURL = url
            note = tr("Heatmap CSV saved","已保存热图 CSV")
        } catch {failure = error.localizedDescription}
    }
}

extension HeatmapSettings.Scale {
    func title(_ m:Workspace) -> String {
        switch self {
        case .relative: return m.tr("Asinh by marker","Asinh 按通道")
        case .percentile: return m.tr("All events P1–P99","全体事件 P1–P99")
        case .background: return m.tr("Background","背景校正")
        }
    }
    func explanation(_ m:Workspace, transform:String) -> String {
        switch self {
        case .relative:
            return m.tr("For each marker, transform the group medians with asinh(median / 150). The highest positive value is 1. Nonpositive medians are gray. Even a weak signal can be the highest in its column.",
                        "每个通道分别计算 Asinh（群中位数 ÷ 150），再除以本列最大的正变换值。中位数 ≤ 0 显示为灰色。弱信号也可能是本列最高值，颜色深浅只适合同列比较。")
        case .percentile:
            return m.tr("Each event is one measurement. For each channel, pool all events assigned to groups across tubes. The 1st and 99th percentiles set the color limits. Colors show where each group median falls in that range (\(transform) for signals).",
                        "一个事件是一条采集记录。每个通道汇集各管父门中已分群的全部事件，以第 1、99 百分位为色阶两端。颜色表示群中位数在这段范围内的位置，信号通道沿用分群时的 \(transform) 标度。")
        case .background:
            return m.tr("Subtract each channel’s negative threshold from its linear group medians, then apply Asinh by marker. Gray indicates a median at or below the threshold. Blank thresholds use 0.",
                        "在每个通道内，先从线性群中位数中减去该通道的阴性阈值，再按 Asinh 模式归一化。中位数不超过阈值时显示灰色。留空按 0 计算。")
        }
    }
}

struct HeatmapThresholdEditor:View {
    @ObservedObject var m:Workspace
    let run:ClusterRun
    let heatmap:PhenotypeHeatmap
    @Environment(\.dismiss) private var dismiss
    @State private var fields:[String:String]
    @FocusState private var focused:String?
    private var markers:[String] {run.options.markers ?? run.options.features}

    init(m:Workspace,run:ClusterRun,heatmap:PhenotypeHeatmap) {
        self.m = m; self.run = run; self.heatmap = heatmap
        _fields = State(initialValue:run.heatmap.thresholds.mapValues{String($0)})
    }
    private func entry(_ key:String) -> String {
        (fields[key] ?? "").trimmingCharacters(in:.whitespacesAndNewlines)
    }
    private func threshold(_ key:String) -> Double? {
        let text = entry(key)
        if text.isEmpty {return 0}
        guard let value = Double(text), value.isFinite else {return nil}
        return value
    }
    private func apply() {
        var next = HeatmapSettings(scale:.background)
        for key in markers where !entry(key).isEmpty {
            guard let value = threshold(key) else {return}
            next.thresholds[key] = value
        }
        m.setHeatmap(next,for:run.id)
        dismiss()
    }
    private func row(_ i:Int) -> some View {
        let key = markers[i], value = threshold(key)
        let values = heatmap.medians.compactMap{$0.indices.contains(i) ? $0[i] : nil}
        let span = values.isEmpty ? "—" : String(format:"%.5g – %.5g",values.min()!,values.max()!)
        return HStack(spacing:12) {
            Text(m.label(key)).lineLimit(1).truncationMode(.middle).help(m.label(key))
                .frame(maxWidth:.infinity,alignment:.leading)
            Text(span).frame(width:136,alignment:.trailing).minimumScaleFactor(0.75).lineLimit(1)
            TextField("0",text:Binding(get:{fields[key] ?? ""},set:{fields[key] = $0}))
                .focused($focused,equals:key)
                .accessibilityLabel(m.label(key)).textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing).frame(width:98)
                .overlay(RoundedRectangle(cornerRadius:5).strokeBorder(value == nil ? Color.red : Color.clear))
            if let value {
                Text("\(values.filter{$0 > value}.count) / \(values.count)").frame(width:88,alignment:.trailing)
            } else {Text(m.tr("Invalid","无效")).foregroundStyle(.red).frame(width:88,alignment:.trailing)}
        }.monospacedDigit().font(.system(size:12)).frame(height:35)
    }
    var body:some View {
        let valid = markers.allSatisfy{threshold($0) != nil}
        VStack(alignment:.leading,spacing:12) {
            Text(m.tr("Negative thresholds","阴性阈值")).font(.title3.bold())
            Text(run.name).sectionHeading().lineLimit(1)
            Text(m.tr("Enter thresholds in linear channel units. Blank fields use 0. Group medians at or below each threshold are gray. Applying these values only changes heatmap colors for this run.",
                      "填写各通道的线性阈值，可输入负数，留空按 0 计算。群中位数不超过阈值时显示灰色。应用后仅更改本次分群的热图着色。"))
                .supporting().fixedSize(horizontal:false,vertical:true)
            HStack(spacing:12) {
                Text(m.tr("Marker · Channel","标记 · 通道")).frame(maxWidth:.infinity,alignment:.leading)
                Text(m.tr("Median range","群中位数范围")).frame(width:136,alignment:.trailing)
                Text(m.tr("Threshold","阴性阈值")).frame(width:98,alignment:.trailing)
                Text(m.tr("Groups above","超阈值群数")).frame(width:88,alignment:.trailing)
            }.supporting().padding(.trailing,16)
            Divider()
            ScrollView {
                VStack(spacing:1) {
                    ForEach(markers.indices,id:\.self){i in row(i)}
                }.padding(.trailing,16)
            }.frame(height:min(286,CGFloat(markers.count)*36))
            Divider()
            HStack(spacing:12) {
                Button(m.tr("Reset all","全部重置")) {fields = [:]}.buttonStyle(.plain).foregroundStyle(Theme.green)
                if !valid {Text(m.tr("Enter a finite number.","请输入有效数值。")).foregroundStyle(.red)}
                Spacer()
                Button(m.tr("Cancel","取消")) {dismiss()}.keyboardShortcut(.cancelAction)
                Button(m.tr("Apply correction","应用背景校正"),action:apply).keyboardShortcut(.defaultAction).disabled(!valid)
            }
        }.padding(21).frame(width:580).background(Theme.surface)
            .task {await Task.yield(); focused = markers.first}
    }
}
