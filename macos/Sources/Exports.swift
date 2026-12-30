import SwiftUI
import UniformTypeIdentifiers

func spreadsheetLabel(_ value:String) -> String {
    let s = value.trimmingCharacters(in:.whitespacesAndNewlines)
    let prefix = s.first.map { "=+-@".contains($0) } == true ? "'" : ""
    return prefix + value
}

struct DataExport {
    let doc: Project
    let frame: Frame
    let linked: LinkedMap?

    private func quote(_ value: String) -> String {
        "\"" + spreadsheetLabel(value).replacingOccurrences(of:"\"",with:"\"\"") + "\""
    }
    func csv(_ panel: Panel, events: Bool = false) throws -> Data {
        let common = "sample,sample_id,parent"
        let item = doc.reportFor(panel)
        let run = linked.flatMap { doc.embeddings?[$0.index] }
        let parent = panel == .umap ? run?.options.parent : item?.options.parent
        let prefixes = frame.samples.map { quote($0.file)+",s_"+$0.sha.prefix(20)+","+quote(parent ?? doc.focus) }
        var data = Data()
        func line(_ s: String) { data.append(contentsOf:s.utf8); data.append(10) }
        if panel == .compensation {
            let adj = doc.residual ?? Adjustment(frame.channels.filter{$0.role == "signal"}.map(\.name))
            line("source_to_receiver_percent," + adj.detectors.map(quote).joined(separator:","))
            for (i,row) in adj.matrix.enumerated() {
                line(quote(adj.detectors[i]) + "," + row.map{String($0*100)}.joined(separator:","))
            }
        } else if panel == .board {
            line("sample,sample_id,group,acquired,retained")
            let groups = doc.groupNames
            for (i,sample) in frame.samples.enumerated() {
                let count = sample.stats[0].count
                line([quote(sample.file), "s_" + sample.sha.prefix(20), quote(groups[i]),
                      String(sample.acquired ?? count), String(count)].joined(separator:","))
            }
        } else if panel == .umap, let run, let linked {
            let preview = run.details.count < run.details.available ? "preview" : "full"
            line(common+",run_id,mode,row_index,umap_1,umap_2,selected,highlight_gate,in_highlight_gate,cluster,cluster_run_id,n_neighbors,min_dist,epochs,seed,spread,learning_rate,negative_sample_rate,umap_backend,n_jobs")
            let clustering = doc.cluster
            let metadata = ",\(run.details.neighbors),\(run.details.minDist),\(run.details.epochs),\(run.details.seed)"
                + ",\(run.options.spread ?? 1),\(run.options.effectiveLearningRate),\(run.options.negativeSampleRate ?? 5)"
                + "," + quote(run.details.backend ?? "mlx-legacy") + "," + (run.details.nJobs.map(String.init) ?? "")
            let gate = quote(linked.filter.gate ?? "")
            let base = prefixes.map { $0 + "," + run.id.uuidString + "," + preview }
            run.keys.withUnsafeBytes { raw in
                let ids = raw.bindMemory(to:UInt32.self)
                run.xy.withUnsafeBytes { points in
                    let xy = points.bindMemory(to:Float.self)
                    linked.source.withUnsafeBytes { original in
                        let values = original.bindMemory(to:Float.self)
                        for i in 0..<run.details.count {
                            let tube = Int(ids[2*i])
                            if !linked.includes(tube) {continue}
                            let member = linked.filter.gate == nil ? "" : String(Int(values[i*4+3]))
                            let cluster = linked.clusterIDs.isEmpty || linked.clusterIDs[i] == 0 ? "" : clustering?.options.group(linked.clusterIDs[i]-1) ?? ""
                            line("\(base[tube]),\(ids[i*2+1]),\(xy[2*i]),\(xy[2*i+1]),\(run.selection?[i] ?? 0),\(gate),\(member),\(cluster)," + (cluster.isEmpty ? "" : clustering?.id.uuidString ?? "") + metadata)
                        }
                    }
                }
            }
        } else if let report = item {
            let o = report.options, r = report.result
            switch panel {
            case .statistics:
                let fields = r.statAxes == nil ? ["count","mean","median"] : o.statisticsColumns
                let columns = r.statAxes == nil ? fields.map{StatColumn(key:$0)} : o.displayColumns
                let refs = o.usesReference ? o.references : []
                func header(_ key:String,_ index:Int?) -> String {
                    guard let index, refs.count > 1 else {return key}
                    return quote(key+" · "+refs[index])
                }
                let refHeader = refs.indices.map { i in
                    "," + ["reference","reference_status","reference_count"].map{header($0,i)}.joined(separator:",")
                }.joined()
                let pHeader = fields.contains("percentile") ? ",percentile_n" : ""
                let graph = fields.contains("graphGeoMean") || fields.contains("mode")
                let graphHeader = graph ? ",graph_scale,graph_low,graph_high,graph_bins" : ""
                let labels = ["pctParent":"pct_parent","pctGrand":"pct_grandparent","pctTotal":"pct_all",
                              "pctReference":"intersection_pct_of_reference","pctTarget":"intersection_pct_of_target"]
                let names = columns.map{header(labels[$0.key] ?? $0.key,$0.reference)}.joined(separator:",")
                line("sample,sample_id,population,parent,grandparent,strategy,status,channel,marker" + refHeader + pHeader + graphHeader + "," + names)
                for row in r.rows {
                    let sample = frame.samples[row.index]
                    let status = row.missing == true ? "missing" : row.count == 0 ? "empty" : "ok"
                    let independent = r.independentSamples?.contains(row.index) ?? (doc.strategy(row.index) != nil)
                    let scope = independent ? "independent" : "shared"
                    for j in 0..<max(1,o.features.count) {
                        let feature = o.features.isEmpty ? "" : o.features[j]
                        let marker = frame.channels.first{$0.name == feature}?.marker ?? ""
                        var cells = [quote(sample.file),"s_"+String(sample.sha.prefix(20)),quote(row.gate ?? o.parent),
                                     quote(row.parentGate ?? ""),quote(row.grandGate ?? ""),scope,status,quote(feature),quote(marker)]
                        for (i,ref) in refs.enumerated() {
                            let c = row.comparison(i)
                            let state = c.refMissing == true ? "missing" : c.refCount == nil ? "" : c.refCount == 0 ? "empty" : "ok"
                            cells += [quote(ref),state,c.refCount.map{String($0)} ?? ""]
                        }
                        if fields.contains("percentile") { cells.append(String(o.percentile ?? 95)) }
                        if graph, let axis = r.statAxes?[j] {
                            cells += [axis.scale,String(axis.bounds[0]),String(axis.bounds[1]),String(axis.bins)]
                        }
                        cells += columns.map { column in
                            let key = column.key
                            guard let value = row.value(key,j,reference:column.reference ?? 0) else {return ""}
                            return key == "count" || key == "intersection" ? String(format:"%.0f",value) : String(value)
                        }
                        line(cells.joined(separator:","))
                    }
                }
            case .cycle:
                line(common+",dna_channel,events,included,fit_status,lower,upper,g0_g1_pct,s_pct,g2_m_pct,peak_1,peak_2,relative_l1")
                for f in r.cycles {
                    let limits = [f.low,f.high].map{$0.map{String($0)} ?? ""}.joined(separator:",")
                    let values = (f.fractions ?? []) + (f.peaks ?? []) + [f.residual ?? 0]
                    let metrics = f.valid ? values.map{String($0)}.joined(separator:",") : ",,,,,"
                    let status = f.valid ? "estimated" : "rejected"
                    line("\(prefixes[f.index]),\(quote(o.features[0])),\(f.total),\(f.included ?? 0),\(status),\(limits),\(metrics)")
                }
            case .clusters:
                let id = doc.cluster?.id.uuidString ?? ""
                let metadata = [id,o.method,String(o.k),String(r.training ?? r.rows.reduce(0){$0+$1.count}),
                                String(o.seed ?? 42),o.transform ?? "logicle",String(o.standardize ?? true),
                                String(o.epochs ?? 30),o.side.map(String.init) ?? "",quote(o.features.joined(separator:"|"))]
                                .joined(separator:",")
                if events, let labels = r.assignments {
                    line(common+",row_index,cluster,run_id,som_node,distance")
                    let nodes = r.nodes?.withUnsafeBytes{Array($0.bindMemory(to:UInt16.self))}
                    let distances = r.distances?.withUnsafeBytes{Array($0.bindMemory(to:Float.self))}
                    labels.withUnsafeBytes { bytes in
                        let ids = bytes.bindMemory(to:UInt32.self)
                        for i in stride(from:0,to:ids.count,by:3) {
                            let group = o.group(Int(ids[i+2]))
                            let som = nodes.map{String(Int($0[i/3])+1)} ?? ""
                            let distance = distances.map{String($0[i/3])} ?? ""
                            line("\(prefixes[Int(ids[i])]),\(ids[i+1]),\(group),\(id),\(som),\(distance)")
                        }
                    }
                } else {
                    let profileName = o.standardize == false ? "pooled_mean_" : "pooled_z_"
                    let header = o.features.map{quote(profileName+$0)}
                    let markers = r.heat == nil ? [] : (o.markers ?? o.features)
                    let heat = markers.map{quote("pooled_scaled_median_"+$0)}
                    line(common+",cluster,count,denominator,pct_parent,run_id,method,k,training_n,seed,signal_transform,zscore,epochs,grid_side,features,"+(header+heat).joined(separator:","))
                    for row in r.rows {
                        for j in 0..<o.k {
                            let n = row.sizes![j]
                            let pct = row.count == 0 ? "" : String(Double(n)*100/Double(row.count))
                            let empty = r.heat?[j].isEmpty == true
                            let cells = empty ? Array(repeating:"",count:header.count+heat.count) :
                                (r.profiles[j]+(r.heat?[j] ?? [])).map{String($0)}
                            line("\(prefixes[row.index]),\(o.group(j)),\(n),\(row.count),\(pct),\(metadata),"+cells.joined(separator:","))
                        }
                    }
                }
            default: throw Failure("No result")
            }
        } else {throw Failure("No result")}
        return data
    }
}

private struct Printable: View {
    @ObservedObject var m: Workspace
    let panel: Panel
    let frame: Frame
    var mapOnly:(Figure,BoardTile)?
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            if let (figure,tile) = mapOnly {
                FigurePanel(m:m,frame:frame,item:figure,preview:tile).frame(width:520)
            } else if panel == .gating {
                let outside = frame.outsideCount(histogram:m.project.isHistogram)
                Text((m.sample?.label ?? "")+" · "+m.gateLabel(m.project.focus)+" · "+frame.count.formatted() +
                     (outside > 0 ? m.tr(" · Outside "," · 图外 ")+outside.formatted() : "")).font(.headline)
                PlotBoard(model:m,frame:frame,printing:true).frame(width:760,height:720)
            } else if panel == .layout {
                LayoutPrint(m:m,frame:frame)
            } else if panel == .umap, let map = m.linked, let run = m.project.embeddings?[map.index] {
                let mode = run.details.count == run.details.available ? m.tr("Full","全量") : m.tr("Preview","抽样预览")
                Text("UMAP \(map.index+1) · \(mode) · \(m.gateLabel(run.options.parent)) · \(run.details.count.formatted())").font(.headline)
                let color = map.filter.color == MapFilter.byCluster ? m.tr("Cluster","聚类簇") :
                    map.filter.color == MapFilter.byGroup ? m.tr("Group","分组") : m.tr("Sample","样本")
                let details = [
                    map.rows.colorScale == nil ? m.tr("Color","着色")+" · "+color : nil,
                    map.rows.colorScale.flatMap(map.filter.intensityLabel),
                    map.filter.gate.map(m.gateLabel),
                    map.filter.group.map(m.groupLabel),
                    run.current(m.project) ? nil : m.tr("Historical coordinates","历史坐标"),
                    map.outside > 0 ? m.tr("\(map.outside) offscreen","图外 \(map.outside)") : nil
                ].compactMap { $0 }
                if !details.isEmpty { Text(details.joined(separator:"   ·   ")) }
                if map.filter.color == MapFilter.byCluster {ClusterLegend(m:m,map:map)}
                if let scale = map.rows.colorScale { MapChannelLegend(m:m,scale:scale) }
                HStack(spacing:20) {
                    VStack {
                        Image(decorative:map.left,scale:1).resizable().frame(width:450,height:450).border(Theme.border)
                        Text("UMAP 1 × UMAP 2")
                    }
                    VStack {
                        Image(decorative:map.right,scale:1).resizable().frame(width:450,height:450).border(Theme.border)
                        Text(m.label(map.filter.x)+" × "+m.label(map.filter.y))
                    }
                }
                if map.filter.color == MapFilter.byGroup {
                    let names = Set(run.options.indices.filter(map.includes).map{map.sampleGroups[$0]}).sorted()
                    let colors = map.groupPalette
                    ForEach(names,id:\.self) { name in
                        let count = map.groupCounts(for:name,visibleOnly:true)
                        HStack {
                            Circle().fill(Color(plotRGB:map.filter.legendColor(colors[name]!,group:name))).frame(width:10,height:10)
                            Text(m.groupLabel(name))
                            Text("\(count.selected) / \(count.fitted)")
                        }
                    }
                } else {
                    ForEach(run.options.indices,id:\.self) { i in
                        if map.includes(i) {
                            let c = map.filter.legendColor(LinkedMap.tubes[i % LinkedMap.tubes.count],sample:i)
                            HStack {
                                if map.filter.color.isEmpty {
                                    Circle().fill(Color(red:Double(c >> 16)/255,green:Double(c >> 8 & 255)/255,blue:Double(c & 255)/255)).frame(width:10,height:10)
                                }
                                Text(frame.samples[i].label)
                                if map.highlighting {Text("\(map.counts[i] ?? 0) /")}
                                Text("\(map.totals[i] ?? 0)")
                            }
                        }
                    }
                }
            } else if let report = m.project.reportFor(panel) {
                ReportSheet(m:m,report:report)
            }
        }.fixedSize().padding(24).font(.system(size:13)).foregroundStyle(Theme.ink).background(.white)
    }
}

extension Workspace {
    var readyToExport: Bool {
        if importing { return false }
        if [Panel.compensation,.layout].contains(panel) && frame?.hasPendingSamples == true { return false }
        switch panel {
        case .layout: return !project.currentLayout.figures.isEmpty && project.currentLayout.figures.allSatisfy({layouts[$0.id] != nil})
        case .board: return frame != nil
        case .compensation: return (frame?.channels.filter{$0.role == "signal"}.count ?? 0) >= 2
        case .gating: return frame != nil
        case .umap: return linked != nil
        default: return report != nil
        }
    }
    @MainActor func export() {
        if panel.isTool || (panel == .statistics && comparingGroups) {
            if busy == nil && !importing { analysisExportRequest = UUID() }
            return
        }
        guard readyToExport, busy == nil else { return }
        if panel == .layout { savePNG(for:.layout) } else if panel == .gating { exportGates() } else {exportResult()}
    }
    @MainActor func exportHandoff() {
        guard frame != nil, busy == nil, !importing else { return }
        let doc = project
        let runs = HandoffSelection(doc)
        let chooser = NSOpenPanel()
        chooser.canChooseDirectories = true
        chooser.canChooseFiles = false
        chooser.canCreateDirectories = true
        chooser.title = tr("Export to R / Python","导出到 R / Python")
        let included = [tr("all samples and gates","全部样本和门"),
                        runs.umap == nil ? nil : "UMAP",
                        runs.cluster == nil ? nil : tr("cluster labels","聚类标签")].compactMap { $0 }
        let contents = included.joined(separator:tr(", ","、"))
        var message = tr("Export \(contents) with R and Python scripts.",
                         "导出\(contents)，附 R 和 Python 读取脚本。")
        if doc.biologicalIDs?.values.contains(where:{ !$0.isEmpty }) == true {
            message += tr("\nIncludes sample names, groups and biological IDs.",
                          "\n文件中包含样本名、分组和生物学样本 ID。")
        }
        if !runs.omitted.isEmpty {
            let skipped = runs.omitted.map { $0 == "umap" ? "UMAP" : tr("clustering","聚类") }
                .joined(separator:tr(" and ","和"))
            message += tr("\nThis export will skip outdated results for \(skipped).",
                          "\n所选\(skipped)与当前分析不匹配，本次将跳过。")
        }
        chooser.message = message
        chooser.prompt = runs.omitted.isEmpty ? tr("Export Here","导出到此处") : tr("Skip and Export","跳过并导出")
        guard chooser.runModal() == .OK, let root = chooser.url else { return }
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let url = root.appendingPathComponent("CytoRhytm-R-Python-" + stamp.string(from:Date()))
        calculate(.handoff(UUID()),tr("Exporting to R / Python","正在导出到 R / Python")) { worker,token in
            try worker.handoff(doc,to:url,token)
        } apply: { _ in
            self.exportURL = url
            self.note = self.tr("R / Python export saved","R / Python 导出已保存")
        }
    }
    @MainActor func exportResult(events: Bool = false) {
        guard let frame, busy == nil else {return}
        let tab = panel
        let dialog = NSSavePanel()
        dialog.allowedContentTypes = [.commaSeparatedText]
        dialog.nameFieldStringValue = "CytoRhytm-\(tab.rawValue)" + (events ? "-events" : "") + ".csv"
        guard dialog.runModal() == .OK, let url = dialog.url else {return}
        let result = DataExport(doc:project,frame:frame,linked:linked)
        calculate(.export(UUID()),tr("Exporting CSV","正在导出 CSV")) { _,_ in
            try result.csv(tab,events:events).write(to:url,options:.atomic)
        } apply: { _ in self.exportURL = url; self.note = self.tr("CSV saved","CSV 已保存") }
    }
    @MainActor func png(_ tab: Panel,mapOnly:Bool = false) throws -> Data {
        guard let frame else {throw Failure("Missing view")}
        if tab == .layout {
            let page = project.currentLayout
            guard !page.figures.isEmpty, page.figures.allSatisfy({layouts[$0.id] != nil}) else {
                throw Failure(tr("Restore missing plots before exporting.","请先恢复缺失图形再导出。"))
            }
            let size = page.canvasSize
            guard max(size.width,size.height) < 16000, size.width*size.height < 32000000 else {
                throw Failure(tr("Canvas too large for PNG. Reduce the layout or split it into pages.","画布过大，请缩小排图或分成多页导出。"))
            }
        }
        let figure:(Figure,BoardTile)?
        if tab == .gating,let view = gateProjection {figure = (view.figure,view.tile)}
        else {figure = mapOnly ? try currentMapFigure() : nil}
        let renderer = ImageRenderer(content:Printable(m:self,panel:tab,frame:frame,mapOnly:figure).environment(\.colorScheme,.light))
        renderer.scale = 2
        guard let bitmap = renderer.cgImage,
              let data = NSBitmapImageRep(cgImage:bitmap).representation(using:.png,properties:[:]) else {
            throw Failure(tr("Could not render the image","无法生成图片"))
        }
        return data
    }
    @MainActor func savePNG(for tab: Panel,mapOnly:Bool = false) {
        guard busy == nil else {return}
        let dialog = NSSavePanel()
        dialog.allowedContentTypes = [.png]
        dialog.nameFieldStringValue = mapOnly ? "CytoRhytm-UMAP.png" : "CytoRhytm-\(tab.rawValue).png"
        guard dialog.runModal() == .OK, let url = dialog.url else {return}
        do {
            try png(tab,mapOnly:mapOnly).write(to:url,options:.atomic)
            exportURL = url; note = tr("PNG saved","图片已保存")
        } catch { failure = error.localizedDescription }
    }
}
