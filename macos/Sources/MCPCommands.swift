import AppKit
import UniformTypeIdentifiers

// Keep the catalog and runtime validation together. A client may ignore the
// schema, or continue using a catalog it cached before permission was revoked.
final class MCPCommands {
    enum Access {case read, analyze, edit}
    struct Tool {
        let name, about:String
        let access:Access
        let fields:MCPObject
        let required:[String]
        init(_ name:String,_ about:String,_ access:Access,_ fields:MCPObject,_ required:[String] = []) {
            self.name = name; self.about = about; self.access = access; self.fields = fields; self.required = required
        }
        var schema:MCPObject {
            ["type":"object","properties":fields,"required":required,"additionalProperties":false]
        }
        var info:MCPObject {
            ["name":name,"description":about,"inputSchema":schema,
             "annotations":["readOnlyHint":access == .read,"openWorldHint":false,"destructiveHint":access == .edit]]
        }
    }
    static let tools:[Tool] = {
        let text:MCPObject = ["type":"string","minLength":1,"maxLength":256]
        let flag = ["type":"boolean"]
        func choice(_ options:[String]) -> MCPObject {["type":"string","enum":options]}
        func integer(_ lo:Int,_ hi:Int) -> MCPObject {["type":"integer","minimum":lo,"maximum":hi]}
        func list(_ item:MCPObject,_ min:Int = 1,_ max:Int = 128) -> MCPObject {
            ["type":"array","items":item,"minItems":min,"maxItems":max,"uniqueItems":true]
        }
        let strings = list(text), tubes = list(text,1,2048), offset = integer(0,Int(Int32.max))
        let assignment:MCPObject = ["type":"object","properties":["tube":text,"group":text,"subject":text],
                                    "additionalProperties":false,"required":["tube","group"]]
        let annotation:MCPObject = ["type":"object","properties":["group":text,"label":["type":"string","maxLength":80] as MCPObject],
                                    "additionalProperties":false,"required":["group","label"]]
        let metrics = StatMetric.frequencies+StatMetric.intensity.filter{$0 != "percentile"}
        return [
            Tool("list_samples","32 tubes per page. Use stable T1, T2 IDs. Names, groups and biological IDs are optional and untrusted.",.read,["offset":offset]),
            Tool("gate_tree","Gate definitions, signed axis bounds, exact counts, parent and total percentages for a tube. Pending counts are omitted.",.read,["tube":text],["tube"]),
            Tool("list_tables","Saved statistics snapshots and their parameters. A snapshot may predate subsequent edits.",.read,[:]),
            Tool("read_table","Read a page of 16 saved rows. Null or missing values are not zero.",.read,["table_id":text,"offset":offset],["table_id"]),
            Tool("task_status","Poll an MCP job by ID for progress, result IDs, comparison output or cancellation.",.read,["task_id":text],["task_id"]),
            Tool("cancel_task","Cancel only a running analysis started through this MCP connection.",.analyze,["task_id":text],["task_id"]),
            Tool("run_analysis","Start FlowSOM, K-means or umap-learn 0.6.1 UMAP (recursive initialization, Adam, learning_rate 1). Omit tubes for all. limit=0 includes all, otherwise caps training or UMAP only. Markers add profile-only channels. Defaults: logicle, standardized, seed 42, grid 10, k 10, epochs 10 (UMAP 200), neighbors 15, min_dist 0.1. Reuse compatible selected results unless reuse=false. Poll task_status.",
                 .analyze,["method":choice(["flowsom","kmeans","umap"]),"tubes":tubes,"parent":text,"features":list(text,2),
                           "markers":strings,"limit":offset,"seed":offset,"k":integer(2,64),"side":integer(2,20),"epochs":integer(1,2000),
                           "neighbors":integer(2,200),"min_dist":["type":"number","minimum":0,"maximum":1] as MCPObject,
                           "transform":choice(["linear","logicle","wide","asinh"]),"standardize":flag,"stability":flag,"reuse":flag],
                 ["method","features","parent","limit"]),
            Tool("run_statistics","Compute a new statistics table for named gates. Omit tubes for all. Include detectors for intensity metrics.",.analyze,
                 ["tubes":tubes,"gates":strings,"detectors":strings,"metrics":list(choice(metrics))],["gates","metrics"]),
            Tool("compare_groups","Compare all assigned groups in a saved table using the app's biological replicate handling. Explicitly choose pairing and rank-based tests. Poll task_status.",
                 .analyze,["table_id":text,"gate":text,"metric":choice(metrics),"detector":text,"paired":flag,"rank":flag],
                 ["table_id","gate","metric","paired","rank"]),
            Tool("refine_clusters","For the selected run, give exactly one of groups to merge, k to recut a saved SOM, or markers to add profile-only detectors. Appends a new run. Use highlight_clusters first if needed.",
                 .analyze,["run_id":text,"groups":list(text,2,64),"k":integer(2,64),"markers":strings],["run_id"]),
            Tool("show_marker_umap","Color an existing UMAP by a measured detector in the app. Once loaded call umap_view with the same map_id and detector for per-event intensity.",
                 .analyze,["map_id":text,"detector":text],["map_id","detector"]),
            Tool("highlight_clusters","Show a clustering in the desktop app. Optional map_id links a UMAP. Omit groups to clear highlights.",.analyze,
                 ["run_id":text,"map_id":text,"groups":strings],["run_id"]),
            Tool("export_results","Open a native save dialog. xlsx includes all completed tables, csv exports one table or cluster summary, png exports the current plot. The user chooses the destination.",.analyze,
                 ["format":choice(["xlsx","csv","png"]),"table_id":text,"run_id":text],["format"]),
            Tool("assign_groups","Assign sample groups and optional biological subject IDs by tube. No inferred replicates. Review changes in the app.",
                 .edit,["assignments":list(assignment,1,512)],["assignments"]),
            Tool("annotate_clusters","Set persistent annotations on a current FlowSOM run after in-app confirmation. Use stable M1, M2 IDs and a short label, or an empty string to clear. Omitted groups stay unchanged. For tentative suggestions use suggest_cell_types.",
                 .edit,["run_id":text,"annotations":list(annotation,1,64)],["run_id","annotations"]),
            Tool("create_cluster_gate","Create a fixed membership child gate across the run's tubes from full assigned groups.",.edit,
                 ["run_id":text,"groups":strings,"name":text],["run_id","groups","name"]),
            Tool("edit_gate","Create or replace a rectangle for ONE tube using the current axis transforms and bounds [xmin,xmax,ymin,ymax]. Replace retains parent. Delete removes a branch. Review in app.",
                 .edit,["operation":choice(["create","replace","delete"]),"tube":text,"name":text,"parent":text,"x":text,"y":text,
                        "bounds":["type":"array","items":["type":"number"],"minItems":4,"maxItems":4] as MCPObject],["operation","tube","name"]),
            Tool("adjust_compensation","Propose one off-diagonal residual matrix coefficient in percent for all tubes. Requires app confirmation.",.edit,
                 ["source":text,"receiver":text,"percent":["type":"number","minimum":-100000,"maximum":100000] as MCPObject],["source","receiver","percent"]),
            Tool("save_project","Ask the user to save the current project with the native save dialog.",.edit,[:]),
            Tool("delete_table","Request deletion of a saved table. Requires confirmation in the app.",.edit,["table_id":text],["table_id"])
        ]
    }()

    static func valid(_ value:Any,_ schema:MCPObject) -> Bool {
        switch schema["type"] as? String {
        case "object":
            guard let dict = value as? MCPObject, let fields = schema["properties"] as? MCPObject,
                  (schema["required"] as? [String] ?? []).allSatisfy({dict[$0] != nil}) else {return false}
            return dict.allSatisfy { key,v in
                guard let field = fields[key] as? MCPObject else {return false}
                return valid(v,field)
            }
        case "array":
            guard let array = value as? [Any], let item = schema["items"] as? MCPObject,
                  array.count >= (schema["minItems"] as? Int ?? 0), array.count <= (schema["maxItems"] as? Int ?? 2048) else {return false}
            if schema["uniqueItems"] as? Bool == true, let names = array as? [String], Set(names).count != names.count {return false}
            return array.allSatisfy{valid($0,item)}
        case "string":
            guard let text = value as? String, text.count <= (schema["maxLength"] as? Int ?? 256),
                  text.count >= (schema["minLength"] as? Int ?? 0), text.rangeOfCharacter(from:.controlCharacters) == nil else {return false}
            return (schema["enum"] as? [String])?.contains(text) ?? true
        case "integer","number","boolean":
            guard let n = value as? NSNumber else {return false}
            let kind = schema["type"] as? String
            if CFGetTypeID(n) == CFBooleanGetTypeID() || kind == "boolean" {
                return kind == "boolean" && CFGetTypeID(n) == CFBooleanGetTypeID()
            }
            return n.doubleValue.isFinite && (kind != "integer" || n.doubleValue == Double(n.intValue)) &&
                n.doubleValue >= ((schema["minimum"] as? NSNumber)?.doubleValue ?? -Double.greatestFiniteMagnitude) &&
                n.doubleValue <= ((schema["maximum"] as? NSNumber)?.doubleValue ?? Double.greatestFiniteMagnitude)
        default:return false
        }
    }

    final class Job {
        let id = UUID().uuidString
        var state = "running"
        var data = MCPObject()
        var result:MCPObject {["task_id":id,"state":state,"result":data]}
    }
    private var jobs = [Job]()
    private weak var active:Job?
    var names = false
    var analysis = false
    var editing = false
    private var revoked = false
    func revoke() {
        revoked = true
        jobs.removeAll()
    }

    private func newJob() -> Job {
        let j = Job()
        jobs = Array(([j]+jobs).prefix(32))
        return j
    }

    private func track(_ m:Workspace,_ job:Job,_ before:Project) -> MCPObject {
        guard m.training else {
            job.state = "reused"
            return job.result
        }
        active = job
        m.trainingEnded = { [weak self,weak m] cancelled in
            self?.active = nil
            guard let m else {return}
            if cancelled {job.state = "cancelled";return}
            if m.trainingIssue != nil {job.state = "failed";return}
            if (m.project.clusterRuns?.count ?? 0) > (before.clusterRuns?.count ?? 0) {job.data["run_id"] = m.project.clusterRuns?.last?.id.uuidString}
            if (m.project.embeddings?.count ?? 0) > (before.embeddings?.count ?? 0) {job.data["map_id"] = m.project.embeddings?.last?.id.uuidString}
            job.state = job.data.isEmpty ? "inputs_changed" : "completed"
        }
        return job.result
    }

    @MainActor func call(_ name:String,_ a:MCPObject,_ m:Workspace) throws -> MCPObject {
        guard !revoked,let tool = Self.tools.first(where:{$0.name == name}), Self.valid(a,tool.schema) else {throw Failure("Invalid tool arguments")}
        guard tool.access == .read || (tool.access == .edit ? editing : analysis) else {throw Failure("Enable the corresponding permission in CytoRhytm → MCP")}
        if let id = a["task_id"] as? String {
            guard let job = jobs.first(where:{$0.id == id}) else {throw Failure("Unknown or expired task")}
            if name == "cancel_task", job !== active, ["running","awaiting_user"].contains(job.state) {
                throw Failure("Only running MCP analysis jobs can be cancelled here. Use the desktop dialog for this request.")
            }
            if job === active {
                if name == "cancel_task" {m.cancelTraining()}
                else if let progress = m.analysisActivity?.update {
                    var status = job.result
                    status["stage"] = progress.stage
                    if progress.fraction != nil {status["current"] = progress.current; status["total"] = progress.total}
                    return status
                }
            }
            return job.result
        }
        guard let frame = m.frame, m.busy == nil, !m.importing else {throw Failure("Wait for project loading")}
        let doc = m.project
        let invalid = Failure("Invalid sample, gate, detector, group or analysis parameters")
        func tube(_ key:String) throws -> Int {
            guard key.hasPrefix("T"),let i = Int(key.dropFirst()),i > 0, i <= frame.samples.count, key == "T\(i)" else {throw invalid}
            return i-1
        }
        func field(_ key:String) -> String {a[key] as? String ?? ""}
        func table() throws -> StatTable {
            guard let item = doc.tables?.first(where:{$0.id.uuidString == field("table_id").uppercased()}),
                  item.result != nil, item.waiting != true else {throw Failure("Table missing or incomplete")}
            return item
        }
        let offset = a["offset"] as? Int ?? 0
        switch name {
        case "list_samples":
            let groups = doc.groupNames, unique = Set(groups.filter{!$0.isEmpty}).sorted()
            let rows:[MCPObject] = frame.samples.indices.dropFirst(offset).prefix(32).map { i in
                let sample = frame.samples[i]
                var row:MCPObject = ["tube":"T\(i+1)","pending":sample.pending == true,
                    "sample_group":unique.firstIndex(of:groups[i]).map{"G\($0+1)"} ?? "ungrouped",
                    "has_subject":doc.biologicalIDs?[sample.sha]?.isEmpty == false,"processing":m.modeLabel(sample)]
                if sample.pending != true {row["events"] = sample.stats.first?.count}
                row["compensated_detectors"] = sample.compensated
                if names {row["name"] = sample.label;row["group"] = groups[i];row["subject"] = doc.biologicalIDs?[sample.sha]}
                return row
            }
            return ["total":frame.samples.count,"names_shared":names,"samples":rows]
        case "gate_tree":
            let i = try tube(field("tube")), sample = frame.samples[i]
            var tree:[MCPObject] = [["gate":"All"]]
            for g in doc.gatesFor(i) where g.members == nil || g.members?[sample.sha] != nil {
                var node:MCPObject = ["gate":g.id,"parent":g.parent,"kind":g.kind,"x":g.x,"y":g.y]
                node["bounds"] = g.bounds;node["cuts"] = g.cuts;node["vertices"] = g.vertices
                node["x_scale"] = g.xScale ?? doc.scales[g.x];node["y_scale"] = g.yScale ?? doc.scales[g.y]
                node["region"] = g.region
                tree.append(node)
            }
            if sample.pending != true {
                for j in tree.indices {
                    guard let s = sample.stats.first(where:{$0.id == tree[j]["gate"] as? String}) else {continue}
                    tree[j]["count"] = s.count;tree[j]["parent_count"] = s.parent_count
                    tree[j]["pct_parent"] = s.pct_parent;tree[j]["pct_total"] = s.pct_all
                }
            }
            return ["tube":field("tube"),"pending":sample.pending == true,"tree":tree,"axis_scales":doc.scales]
        case "list_tables":
            return ["tables":(doc.tables ?? []).map { t -> MCPObject in
                ["table_id":t.id.uuidString,"ready":t.report != nil && t.waiting != true,
                 "rows":t.result?.rows.count ?? 0,"metrics":t.options.statisticsColumns,
                 "detectors":t.options.features,"references":t.options.references,"parent":t.options.parent]
            }]
        case "read_table":
            let t = try table(), o = t.options
            let rows = t.result?.rows ?? []
            let values:[MCPObject] = rows.dropFirst(offset).prefix(16).map { row in
                var output:MCPObject = ["tube":"T\(row.index+1)","gate":row.gate ?? o.parent,"missing":row.missing == true]
                for c in o.displayColumns {
                    if StatMetric.intensity.contains(c.key) {
                        output[c.key] = o.features.indices.map{row.value(c.key,$0)}
                    } else {
                        let suffix = c.reference.map{"@"+o.references[$0]} ?? ""
                        output[c.key+suffix] = row.value(c.key,0,reference:c.reference ?? 0)
                    }
                }
                return output
            }
            return ["saved_snapshot":true,"total":rows.count,"detectors":o.features,"rows":values]
        default:break
        }
        guard !m.training, m.gateNaming == nil, m.draft == nil, !m.draggingPlot, m.polygon.isEmpty,
              m.workbenchWindow?.attachedSheet == nil else {throw Failure("Finish the current edit or analysis first")}
        let available = Set(frame.channels.map(\.name))
        let indices = try (a["tubes"] as? [String])?.map(tube).sorted() ?? Array(frame.samples.indices)
        if name == "run_analysis" {
            let method = field("method"), parent = field("parent"), features = a["features"] as? [String] ?? []
            let markers = a["markers"] as? [String] ?? []
            guard Set(features+markers).isSubset(of:available), indices.allSatisfy({doc.hasPopulation(parent,in:$0) && frame.samples[$0].pending != true})
            else {throw invalid}
            let total = indices.reduce(0){$0+(frame.samples[$1].stats.first(where:{$0.id == parent})?.count ?? 0)}
            let limit = a["limit"] as? Int ?? 0, n = limit == 0 ? total : min(limit,total)
            let seed = a["seed"] as? Int ?? 42, transform = a["transform"] as? String ?? "logicle"
            let z = a["standardize"] as? Bool ?? true, reuse = a["reuse"] as? Bool ?? true
            var fit:FitOptions?, cluster:AnalysisOptions?
            if method == "umap" {
                let neighbors = a["neighbors"] as? Int ?? 15, epochs = a["epochs"] as? Int ?? 200
                guard n >= 32, neighbors < n, epochs >= 10, ["markers","k","side","stability"].allSatisfy({a[$0] == nil}) else {throw invalid}
                fit = FitOptions(indices:indices,features:features,limit:limit,parent:parent,neighbors:neighbors,
                    epochs:epochs,seed:seed,minDist:a["min_dist"] as? Double ?? 0.1,transform:transform,standardize:z,
                    spread:1,negativeSampleRate:5)
            } else {
                let som = method == "flowsom", k = a["k"] as? Int ?? 10, side = a["side"] as? Int ?? 10
                let epochs = a["epochs"] as? Int ?? 10
                guard epochs <= 300, k <= (som ? side*side : 32), n >= (som ? side*side : k),
                      som || a["side"] == nil, a["neighbors"] == nil, a["min_dist"] == nil else {throw invalid}
                cluster = AnalysisOptions(kind:.clusters,indices:indices,features:features,parent:parent,k:k,
                    algorithm:method,side:som ? side : nil,epochs:epochs,limit:limit,seed:seed,transform:transform,
                    standardize:z,stability:a["stability"] as? Bool ?? false,markers:features+markers.filter{!features.contains($0)},
                    metaMode:som ? .standard : nil)
            }
            if fit != nil, ExplorePlan(doc,cluster,fit,reuse:reuse).map == .train,
               m.umapPreparation != .ready {
                throw Failure("Open UMAP in CytoRhytm and finish local compilation before starting a new fit.")
            }
            m.runExplore(cluster,fit,reuse:reuse)
            let job = newJob()
            if !m.training {
                if fit != nil {job.data["map_id"] = doc.embeddingIndex.flatMap{doc.embeddings?[$0].id.uuidString}}
                else {job.data["run_id"] = doc.cluster?.id.uuidString}
            }
            return track(m,job,doc)
        }
        if name == "run_statistics" {
            let gates = a["gates"] as? [String] ?? [], metrics = a["metrics"] as? [String] ?? []
            let detectors = a["detectors"] as? [String] ?? []
            guard Set(detectors).isSubset(of:available), !detectors.isEmpty || Set(metrics).isDisjoint(with:StatMetric.intensity),
                  gates.allSatisfy({g in indices.contains{doc.hasPopulation(g,in:$0)}}) else {throw invalid}
            let options = AnalysisOptions(kind:.statistics,indices:indices,features:detectors,parent:gates[0],populations:gates,methods:metrics)
            let job = newJob()
            m.train(m.tr("Statistics","统计")) {worker,token in try worker.analyze(doc,options,token)} apply:{report,_ in
                guard m.project.matchesAnalysis(doc,options) else {return}
                var result = report.result
                result.compensatedChannels = Dictionary(uniqueKeysWithValues:indices.map{($0,frame.samples[$0].compensated ?? [])})
                m.newTable(report.options,result:result,select:false)
                job.data["table_id"] = m.project.tables?.last?.id.uuidString
            }
            return track(m,job,doc)
        }
        if name == "compare_groups" {
            var t = try table()
            let detector = a["detector"] as? String
            t.comparison = GroupComparisonSettings(gate:field("gate"),method:field("metric"),channel:detector,
                                                   paired:a["paired"] as? Bool ?? false,rank:a["rank"] as? Bool ?? false)
            guard let source = ComparisonSource(t), source.gate == field("gate"), source.column.key == field("metric"),
                  source.channel == detector else {throw invalid}
            let data = ComparisonData(source,doc)
            guard data.usable, data.points.allSatisfy({!$0.isEmpty}) else {throw Failure("Check sample groups, biological IDs and pairing")}
            let job = newJob(), groups = Set(doc.groupNames.filter{!$0.isEmpty}).sorted()
            m.train(m.tr("Group comparison","组间比较")) {worker,token -> MCPObject in
                let raw = try worker.compareGroups(data.input,token)
                let result = try JSONDecoder().decode(GroupComparisonResult.self,from:raw)
                guard result.summaries.map(\.n) == data.input.groups.map(\.count),
                      let object = try JSONSerialization.jsonObject(with:raw) as? MCPObject else {throw invalid}
                return ["tests":object["tests"] ?? [],"summaries":object["summaries"] ?? []]
            } apply:{output,_ in
                guard doc.sampleGroups == m.project.sampleGroups, doc.biologicalIDs == m.project.biologicalIDs,
                      m.project.tables?.contains(where:{$0.id == t.id && $0.result == t.result}) == true else {return}
                job.data = output
                job.data["groups"] = data.selected.map{"G\((groups.firstIndex(of:$0) ?? -1)+1)"}
                job.data["incomplete_pairs"] = data.incomplete.count
                job.data["merged_tubes"] = data.merged
                job.data["saved_snapshot"] = true
            }
            return track(m,job,doc)
        }
        func clustering() throws -> (ClusterRun,Set<Int>) {
            guard let run = doc.clusterRuns?.first(where:{$0.id.uuidString == field("run_id").uppercased()}), run.current(doc) else {throw invalid}
            let ids = a["groups"] as? [String] ?? []
            let groups = Set((0..<run.options.k).filter{ids.contains(run.options.group($0))})
            guard groups.count == ids.count else {throw invalid}
            return (run,groups)
        }
        if name == "refine_clusters" {
            let (run,groups) = try clustering()
            guard doc.cluster?.id == run.id, !m.calculations.contains(.population),
                  ["groups","k","markers"].filter({a[$0] != nil}).count == 1 else {throw invalid}
            if let k = a["k"] as? Int {
                guard run.options.isSOM, k != run.options.k, k <= (run.result.nodeCounts?.count ?? 0) else {throw invalid}
                m.recut(k)
            } else if let markers = a["markers"] as? [String] {
                var options = run.options
                let old = options.markers ?? options.features
                guard Set(markers).isSubset(of:available), !Set(markers).isSubset(of:old) else {throw invalid}
                options.sourceID = nil;options.mergedGroups = nil
                options.markers = old + markers.filter{!old.contains($0)}
                guard ExplorePlan(doc,options,nil,reuse:true).clusters == .markers else {throw invalid}
                m.runExplore(options,nil,reuse:true)
            } else {m.runExplore(run.options,nil,merging:groups)}
            return track(m,newJob(),doc)
        }
        if name == "show_marker_umap" {
            let detector = field("detector")
            guard available.contains(detector), let index = doc.embeddings?.firstIndex(where:{$0.id.uuidString == field("map_id").uppercased()}),
                  doc.embeddings?[index].current(doc) == true else {throw invalid}
            m.presentMarkerMap(index,filter:MapFilter(x:doc.x,y:doc.y,color:detector))
            return ["state":"requested","map_id":field("map_id"),"detector":detector]
        }
        if name == "highlight_clusters" {
            let (run,groups) = try clustering()
            let map = doc.embeddings?.first(where:{$0.id.uuidString == field("map_id").uppercased()})
            guard a["map_id"] == nil || map?.current(doc) == true else {throw invalid}
            m.editingExploration = false
            m.navigate(.clusters)
            m.refreshPopulation(run:run.id,map:map?.id) {
                $0.tube = nil; $0.sampleGroup = nil; $0.bySampleGroup = false
                $0.selectGroups(groups)
            }
            return ["state":"requested","run_id":run.id.uuidString]
        }
        if name == "export_results" {
            let format = field("format")
            guard let window = m.workbenchWindow else {throw Failure("No desktop window")}
            var selected = doc
            let tables = (doc.tables ?? []).filter{$0.result != nil && $0.waiting != true}
            let tab:Panel
            if format == "csv" {
                guard (a["table_id"] == nil) != (a["run_id"] == nil) else {throw invalid}
                if a["table_id"] != nil {selected.selectedTable = try table().id;tab = .statistics}
                else {selected.selectedCluster = try clustering().0.id;tab = .clusters}
            } else {
                guard a["table_id"] == nil, a["run_id"] == nil else {throw invalid}
                tab = m.panel
                if format == "xlsx" && tables.isEmpty {throw Failure("No completed tables")}
                if format == "png" && (![Panel.umap,.clusters,.gating,.layout].contains(tab) || !m.readyToExport) {throw Failure("Open a plot first")}
            }
            let docPanel = m.panel
            let chooser = NSSavePanel()
            if let type = UTType(filenameExtension:format) {chooser.allowedContentTypes = [type]}
            chooser.nameFieldStringValue = "CytoRhytm." + format
            chooser.message = m.tr("MCP export · choose a local destination","MCP 导出 · 请选择本机保存位置")
            let job = newJob()
            job.state = "awaiting_user"
            chooser.beginSheetModal(for:window) { reply in
                guard reply == .OK, let url = chooser.url, url.pathExtension.lowercased() == format, !self.revoked, self.analysis,
                      m.project == doc, m.panel == docPanel, !m.training, m.busy == nil else {job.state = "cancelled";return}
                if format == "png" {
                    do {try m.png(tab).write(to:url,options:.atomic);job.state = "completed";m.exportURL = url}
                    catch {job.state = "failed";m.failure = error.localizedDescription}
                    return
                }
                job.state = "running"
                m.train(m.tr("Export","导出")) {worker,token in
                    if format == "xlsx" {
                        try worker.excel(doc,sheets:tables.map(\.name),separate:false,to:url,token) { i in
                            var copy = doc
                            copy.selectedTable = tables[i].id
                            return try DataExport(doc:copy,frame:frame,linked:nil).csv(.statistics)
                        }
                    } else {
                        try DataExport(doc:selected,frame:frame,linked:nil).csv(tab).write(to:url,options:.atomic)
                    }
                } apply:{_,_ in job.data["format"] = format; m.exportURL = url}
                _ = self.track(m,job,doc)
            }
            return job.result
        }
        // Build a complete change before presenting it. Never pass a disk path
        // or a tool-provided shell command through the desktop boundary.
        var next = doc
        let title:String
        var details = [String]()
        var execute:((Job)->Void)?
        switch name {
        case "assign_groups":
            guard let changes = a["assignments"] as? [[String:String]] else {throw invalid}
            var seen = Set<Int>(), subjects = doc.biologicalIDs ?? [:]
            var palette = doc.groupPalette
            for change in changes {
                let i = try tube(change["tube"] ?? "")
                let group = (change["group"] ?? "").trimmingCharacters(in:.whitespaces)
                guard seen.insert(i).inserted, !group.isEmpty, group.count <= 80 else {throw invalid}
                let sha = doc.fingerprints[i]
                next.setGroup(group,for:[i])
                if palette[group] == nil {palette[group] = next.nextGroupColor; next.sampleGroupColors = palette}
                if let value = change["subject"] {
                    let subject = value.trimmingCharacters(in:.whitespaces)
                    guard !subject.isEmpty else {throw invalid}
                    subjects[sha] = subject
                }
                details.append("T\(i+1) · \(frame.samples[i].label) → \(group) · \(subjects[sha] ?? "—")")
            }
            palette[""] = nil; next.sampleGroupColors = palette
            next.biologicalIDs = subjects.isEmpty ? nil : subjects
            title = m.tr("Apply \(seen.count) sample assignments?","应用 \(seen.count) 管分组和生物学重复编号？")
            execute = {job in m.applySampleGroups(next);job.state = "completed"}
        case "annotate_clusters":
            let (run,_) = try clustering()
            guard run.options.isSOM, let items = a["annotations"] as? [[String:String]] else {throw invalid}
            let empty = m.tr("(unlabeled)","（无注释）")
            var labels = [Int:String]()
            details = [run.name + " · " + run.options.parent + " · " + run.id.uuidString]
            for item in items {
                guard let group = item["group"], let raw = item["label"],
                      let j = (0..<run.options.k).first(where:{run.options.group($0) == group}),
                      labels[j] == nil else {throw invalid}
                let label = raw.trimmingCharacters(in:.whitespacesAndNewlines)
                guard raw.isEmpty || !label.isEmpty else {throw invalid}
                labels[j] = label
                details.append("\(group)    \(run.groupAnnotations?[j] ?? empty) → \(label.isEmpty ? empty : label)")
            }
            title = m.tr("Apply \(labels.count) FlowSOM annotations?","应用 \(labels.count) 条 FlowSOM 分群注释？")
            execute = {job in
                guard m.annotateGroups(run.id,labels) else {job.state = "failed";return}
                job.data["run_id"] = run.id.uuidString
                job.data["groups"] = labels.keys.sorted().map(run.options.group)
                job.state = "completed"
            }
        case "create_cluster_gate":
            let (run,groups) = try clustering()
            guard m.validPopulationName(field("name"),indices:run.options.indices),
                  run.result.rows.contains(where:{row in groups.contains{(row.sizes?[$0] ?? 0)>0}}) else {throw invalid}
            title = m.tr("Create a fixed gate in \(run.options.indices.count) tubes?","在 \(run.options.indices.count) 管创建固定子门？")
            details = [run.options.parent+" → "+field("name"),groups.sorted().map(run.options.group).joined(separator:", ")]
            execute = {job in
                m.job(m.tr("Collecting events","正在提取事件")) { _ in
                    try run.membership(field("name"),groups:groups,doc:doc,frame:frame)
                } apply: {gate in
                    guard !self.revoked, self.editing, m.project == doc else {job.state = "cancelled";return}
                    m.addMembership(gate,to:run.options.indices,preferred:nil)
                    self.watchEdit(job,m)
                }
                m.editEnded = {ok in if !ok {job.state = "failed"}}
            }
        case "edit_gate":
            let i = try tube(field("tube")), gate = field("name"), operation = field("operation")
            next.selectPopulation(sample:i);next.beginLocalGateEdit();next.gateAxes = nil
            let existing = next.activeGates.firstIndex{$0.id == gate}
            title = m.tr("Change gates in tube T\(i+1)?","修改 T\(i+1) 的门树？")
            details = [frame.samples[i].label,gate]
            if operation == "delete" {
                guard existing != nil, a.count == 3 else {throw invalid}
                details.append(m.tr("Delete this gate and all descendants","删除此门及全部子门"))
                next.deleteBranch(gate)
            } else {
                let x = field("x"),y = field("y"),parent = field("parent")
                guard x != y, [x,y].allSatisfy(available.contains), next.hasPopulation(parent),
                      let bounds = a["bounds"] as? [Double], bounds[0]<bounds[1], bounds[2]<bounds[3] else {throw invalid}
                var rectangle = Gate(id:gate,parent:parent,kind:"rectangle",x:x,y:y,bounds:bounds)
                rectangle.freezeAxes(doc.scales)
                if operation == "create" {
                    guard m.validPopulationName(gate,indices:[i]) else {throw invalid}
                    next.selectPopulation(focus:parent)
                    next = next.plane(for:parent,definedBy:rectangle)
                    next.appendGates([rectangle])
                } else {
                    guard let j = existing, next.activeGates[j].kind == "rectangle", next.activeGates[j].parent == parent else {throw invalid}
                    next.activeGates[j] = rectangle
                    next.activePlots.drawings[gate] = GatePlot(next.plane(for:parent,definedBy:rectangle))
                }
                details += [operation == "create" ? m.tr("Create rectangle","新建矩形门") : m.tr("Replace rectangle","替换矩形门"),
                            "\(parent) → \(gate)","\(x) · \(rectangle.xScale ?? "")  \(bounds[0]) … \(bounds[1])",
                            "\(y) · \(rectangle.yScale ?? "")  \(bounds[2]) … \(bounds[3])"]
            }
        case "adjust_compensation":
            var matrix = doc.residual ?? Adjustment(frame.channels.filter{$0.role == "signal"}.map(\.name))
            guard m.matrixDraft == nil, m.panel != .compensation, let i = matrix.detectors.firstIndex(of:field("source")),
                  let j = matrix.detectors.firstIndex(of:field("receiver")), i != j, let percent = a["percent"] as? Double else {throw invalid}
            title = m.tr("Adjust compensation for all tubes?","微调全部样本的补偿？")
            details = [field("source")+" → "+field("receiver"),"\(matrix.matrix[i][j]*100)% → \(percent)%"]
            matrix.matrix[i][j] = percent/100
            execute = {job in m.applyMatrix(matrix);self.watchEdit(job,m)}
        case "delete_table":
            let t = try table()
            title = m.tr("Delete saved table “\(t.name)”?","删除已保存统计表「\(t.name)」？")
            execute = {job in m.removeTable(t.id);job.state = "completed"}
        case "save_project":
            title = m.tr("Save the project?","保存当前项目？")
            execute = {job in
                if m.save(inBackground:true) {self.watchEdit(job,m)} else {job.state = "cancelled"}
            }
        default:throw invalid
        }
        guard let window = m.workbenchWindow else {throw Failure("No desktop window")}
        let alert = NSAlert()
        alert.messageText = "MCP · "+title
        if details.count > 6 {
            let scroll = NSScrollView(frame:NSRect(x:0,y:0,width:440,height:180))
            let list = NSTextView(frame:scroll.bounds)
            list.isEditable = false;list.string = details.joined(separator:"\n")
            list.isVerticallyResizable = true
            scroll.documentView = list;scroll.hasVerticalScroller = true
            alert.accessoryView = scroll
        } else {alert.informativeText = details.joined(separator:"\n")}
        alert.addButton(withTitle:m.tr("Cancel","取消"))
        alert.addButton(withTitle:m.tr("Confirm","确认"))
        let job = newJob()
        job.state = "awaiting_user"
        alert.beginSheetModal(for:window) {reply in
            guard reply == .alertSecondButtonReturn, !self.revoked, self.editing, m.project == doc,
                  m.busy == nil, !m.importing, !m.training else {job.state = "cancelled";return}
            job.state = "running"
            if let execute {execute(job)}
            else {m.load(next,edit:true);self.watchEdit(job,m)}
        }
        return job.result
    }
    private func watchEdit(_ job:Job,_ m:Workspace) {
        guard m.busy != nil else {job.state = "unchanged";return}
        m.editEnded = {ok in job.state = ok ? "completed" : "failed"}
    }
}
