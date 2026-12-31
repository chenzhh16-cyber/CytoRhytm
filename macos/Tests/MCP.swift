import SwiftUI

// Use only a synthetic, disposable two-tube project. No real Keychain, settings,
// MCP client configuration or open desktop project is accessed by this test.
@main enum MCPTest {
    final class Response:@unchecked Sendable {
        var status:Int?
        var body = Data()
    }
    @MainActor static func main() throws {
        signal(SIGPIPE,SIG_IGN)
        let suite = "org.cytorhytm.mcp-test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName:suite)!
        defer {defaults.removePersistentDomain(forName:suite)}
        let environment = ProcessInfo.processInfo.environment
        let token = environment["CYTO_TEST_TOKEN"] ?? UUID().uuidString
        let m = Workspace(), service = MCPService(defaults:defaults,loadKey:{_ in token})
        service.restore(m)
        precondition(!service.enabled && !service.names && !service.analysis && !service.editing)
        defer { service.stop(); m.shutdownWorkers() }
        func wait(_ condition:()->Bool) throws {
            let start = Date()
            while !condition() {
                if Date().timeIntervalSince(start) > (m.training || m.umapPreparation == .compiling ? 300 : 100) {throw Failure("Timeout")}
                RunLoop.current.run(until:Date().addingTimeInterval(0.01))
            }
        }
        func idle() throws {
            try wait{m.busy == nil && !m.training && !m.calculations.active}
            if let failure = m.failure {throw Failure(failure)}
        }
        var doc = try Project.open(URL(fileURLWithPath:CommandLine.arguments[1]))
        let features = ["Blue-A","Red-A","Green-A"]
        let options = FitOptions(indices:[0,1],features:features,limit:200,parent:"All")
        let details = FitDetails(count:200,available:2000,epochs:10,neighbors:15,seed:42,seconds:0,minDist:0.1,preprocessing:"test")
        let xy = (0..<200).flatMap{[Float($0%20),Float($0/20)]}
        let keys = (0..<200).flatMap{[UInt32($0/100),UInt32($0%100)]}
        var map = Embedding(id:UUID(),options:options,details:details,fingerprints:doc.fingerprints,gates:doc.gates,
            xy:xy.withUnsafeBytes{Data($0)},keys:keys.withUnsafeBytes{Data($0)})
        map.selection = Data((0..<200).map{$0<40 ? 1 : 0})
        var second = map
        second.id = UUID()
        doc.embeddings = [map,second];doc.selectedEmbedding = map.id
        doc.setGroup("Hidden control",for:[0]);doc.setGroup("Hidden treatment",for:[1])
        doc.biologicalIDs = [doc.fingerprints[0]:"Hidden A",doc.fingerprints[1]:"Hidden B"]
        m.load(doc); try idle()
        doc.currentLayout.figures = [m.mapFigure(map,filter:MapFilter(x:doc.x,y:doc.y)),m.mapFigure(second,filter:MapFilter(x:doc.x,y:doc.y))]
        _ = try Project.validated(doc)
        m.load(doc)
        try idle()
        let port = UInt16(environment["CYTO_TEST_PORT"] ?? "") ?? UInt16.random(in:49000...57500)
        precondition(service.port == 48639)
        for text in ["","0","1023","65536","-1","12ab","48639/mcp"] {
            service.editPort(text)
            precondition(service.port == nil)
        }
        service.editPort("65535")
        service.editPort("65536")
        precondition(MCPService(defaults:defaults).port == 65535)
        service.editPort(MCPService.defaultPort)
        precondition(MCPService(defaults:defaults).port == 48639)
        service.editPort(String(port))
        precondition(MCPService(defaults:defaults).port == port)
        service.enable(m)
        try wait{service.ready || service.problem != nil}
        guard service.ready else {throw Failure("Local listener failed")}
        service.editPort("1024")
        precondition(service.port == port && service.codexConfig.contains("http://127.0.0.1:\(port)/mcp"))
        let conflict = MCPService(defaults:UserDefaults(suiteName:suite+".conflict")!)
        defer {defaults.removePersistentDomain(forName:suite+".conflict")}
        conflict.editPort(String(port))
        try conflict.start(Workspace(),secret:UUID().uuidString)
        try wait{conflict.ready || conflict.problem != nil}
        precondition(!conflict.enabled && conflict.problem?.contains(String(port)) == true && service.ready)
        conflict.editPort(MCPService.defaultPort)
        precondition(conflict.problem == nil)
        print("Custom port, persistence, validation, configuration, listener lock and port conflict OK")
        let session = URLSession(configuration:.ephemeral)
        defer {session.invalidateAndCancel()}
        func send(_ method:String,_ params:MCPObject = [:],_ status:Int = 200,bad:Bool = false,origin:Bool = false) throws -> MCPObject {
            var req = URLRequest(url:URL(string:"http://127.0.0.1:\(port)/mcp")!)
            req.httpMethod = "POST"
            req.setValue("Bearer "+(bad ? "invalid" : token),forHTTPHeaderField:"Authorization")
            req.setValue("application/json",forHTTPHeaderField:"Content-Type")
            req.setValue("application/json, text/event-stream",forHTTPHeaderField:"Accept")
            if origin {req.setValue("https://example.org",forHTTPHeaderField:"Origin")}
            var msg:MCPObject = ["jsonrpc":"2.0","method":method,"params":params]
            if status != 202 {msg["id"] = 1}
            req.httpBody = try JSONSerialization.data(withJSONObject:msg)
            let reply = Response()
            session.dataTask(with:req) { data,res,_ in
                DispatchQueue.main.async {
                    reply.body = data ?? Data()
                    reply.status = (res as? HTTPURLResponse)?.statusCode ?? 0
                }
            }.resume()
            try wait{reply.status != nil}
            guard reply.status == status else {throw Failure("HTTP \(reply.status ?? 0) for \(method)")}
            guard status == 200 else {return [:]}
            let outer = try JSONSerialization.jsonObject(with:reply.body) as! MCPObject
            guard let result = outer["result"] as? MCPObject else {throw Failure("Invalid JSON-RPC result")}
            return result
        }
        func call(_ name:String,_ args:MCPObject = [:],error:Bool = false) throws -> MCPObject {
            let result = try send("tools/call",["name":name,"arguments":args])
            let parts = result["content"] as! [MCPObject]
            let text = parts[0]["text"] as! String
            let failed = result["isError"] as? Bool == true
            guard failed == error else {throw Failure("Unexpected \(name) response \(text.prefix(200))")}
            if failed {return [:]}
            if !service.names {
                for privateText in ["Tube A","Tube B","Hidden ",".fcs",doc.fingerprints[0]] {
                    guard !text.contains(privateText) else {throw Failure("Private sample metadata in \(name)")}
                }
            }
            if name == "umap_view" {
                guard parts.count == 2, let b64 = parts[1]["data"] as? String, let image = Data(base64Encoded:b64),
                      NSBitmapImageRep(data:image)?.pixelsWide == 900 else {throw Failure("Missing UMAP PNG")}
            }
            return try JSONSerialization.jsonObject(with:Data(text.utf8)) as! MCPObject
        }
        func complete(_ job:MCPObject) throws -> MCPObject {
            try idle()
            let status = try call("task_status",["task_id":job["task_id"]!])
            guard status["state"] as? String == "completed" else {throw Failure("Task did not complete \(status)")}
            return status["result"] as! MCPObject
        }
        _ = try send("initialize",[:],401,bad:true)
        _ = try send("tools/list",[:],403,origin:true)
        let hello = try send("initialize",["protocolVersion":"2025-06-18"])
        precondition(hello["protocolVersion"] as? String == "2025-06-18")
        _ = try send("notifications/initialized",[:],202)
        let catalog = try send("tools/list")["tools"] as! [MCPObject]
        precondition(catalog.count == MCPCommands.tools.count+MCPExploration.tools.count)
        _ = try call("explore_project")
        _ = try call("list_samples")
        service.names = true
        let named = try call("list_samples")["samples"] as! [MCPObject]
        precondition(named[0]["name"] as? String == "Tube A")
        service.names = false
        _ = try call("gate_tree",["tube":"T1"])
        _ = try call("gate_tree",["tube":"T0"],error:true)
        _ = try call("assign_groups",["assignments":[["tube":"T1","group":"bad"]]],error:true)
        let runArgs:MCPObject = ["method":"flowsom","parent":"All","features":features,"markers":["Violet-A"],"k":4,"epochs":3,"side":4,"limit":400]
        _ = try call("run_analysis",runArgs,error:true)
        print("Handshake, \(catalog.count) tools, local authorization, permission and redaction OK")
        service.analysis = true
        _ = try call("run_analysis",runArgs.merging(["k":true]){_,new in new},error:true)
        let runResult = try complete(call("run_analysis",runArgs))
        let id = runResult["run_id"] as! String
        let annotations:MCPObject = ["run_id":id,"annotations":[["group":"M1","label":"CD8 T"],["group":"M2","label":"待核对"]]]
        _ = try call("annotate_clusters",annotations,error:true)
        let profiles = try call("cluster_profiles",["run_id":id])
        precondition(profiles["parent_count"] as? Int == 2000 && profiles["training_count"] as? Int == 400)
        let rows = profiles["profiles"] as! [MCPObject]
        precondition(rows.count == 4 && rows[0]["median"] as? [Double] == m.project.cluster?.result.markerMedians?[0])
        _ = try call("cluster_profiles",["run_id":id,"groups":["M0"]],error:true)
        _ = try call("cluster_frequencies",["run_id":id])
        let overlay = try call("umap_view",["run_id":id,"map_id":map.id.uuidString,"groups":["M1"],"brush_only":true])
        precondition(overlay["mapped"] as? Int == 200 && overlay["brushed"] as? Int == 40 && overlay["unmatched"] as? Int == 0)
        if CommandLine.arguments.contains("--client") {
            print("Synthetic MCP client test ready")
            fflush(stdout)
            let limit = Date().addingTimeInterval(45)
            while Date() < limit && !FileManager.default.fileExists(atPath:"client.finished") {
                RunLoop.current.run(until:Date().addingTimeInterval(0.02))
            }
        }
        let original = m.project
        let proposal = ["group":"M1","candidate":"Unresolved","detectors":["Blue-A"],"evidence":"Synthetic panel","caveat":"No identity markers"] as MCPObject
        _ = try call("suggest_cell_types",["run_id":id,"suggestions":[proposal]])
        precondition(m.cellSuggestions[m.project.cluster!.id]?["M1"]?.candidate == "Unresolved" && original == m.project)
        _ = try call("suggest_cell_types",["run_id":id,"suggestions":[proposal.merging(["detectors":["missing"]]){_,new in new}]],error:true)
        _ = try call("highlight_clusters",["run_id":id,"map_id":map.id.uuidString,"groups":["M1","M3"]])
        try idle()
        precondition(m.population?.filter.groups == [0,2])
        let reused = try call("run_analysis",runArgs)
        precondition(reused["state"] as? String == "reused")
        try idle()
        print("FlowSOM, profile-only marker, PNG, brush, suggestions, highlight and reuse OK")
        let task = try call("run_analysis",runArgs.merging(["reuse":false,"epochs":300]){_,new in new})
        let cancelled = try call("cancel_task",["task_id":task["task_id"]!])
        precondition(cancelled["state"] as? String == "cancelled" && m.project.clusterRuns?.count == 1)
        let stats = try complete(call("run_statistics",["gates":["All","Region A"],"metrics":["count","pctParent","median"],"detectors":["Blue-A"]]))
        let table = stats["table_id"] as! String
        _ = try call("list_tables")
        let values = try call("read_table",["table_id":table])
        precondition(values["total"] as? Int == 4)
        let comparison = try complete(call("compare_groups",["table_id":table,"gate":"All","metric":"median","detector":"Blue-A","paired":false,"rank":false]))
        precondition((comparison["summaries"] as? [MCPObject])?.count == 2)
        print("Cancellation, statistics, replicate-aware comparison and table readback OK")
        _ = try call("show_marker_umap",["map_id":map.id.uuidString,"detector":"Blue-A"])
        try idle()
        let marker = try call("umap_view",["map_id":map.id.uuidString,"detector":"Blue-A"])
        precondition(marker["intensity_ticks"] != nil)
        let updated = try complete(call("refine_clusters",["run_id":id,"markers":["Orange-A"]]))
        let withMarker = updated["run_id"] as! String
        let cut = try complete(call("refine_clusters",["run_id":withMarker,"k":3]))
        let recut = cut["run_id"] as! String
        let merged = try complete(call("refine_clusters",["run_id":recut,"groups":["M1","M2"]]))
        let mergedID = merged["run_id"] as! String
        let check = try call("cluster_profiles",["run_id":mergedID])
        precondition(check["k"] as? Int == 2 && m.project.clusterRuns?.count == 4)
        print("Marker coloring, add marker, recut and merge OK")
        if CommandLine.arguments.contains("--umap") || CommandLine.arguments.contains("--gpu") {
            try wait {m.umapProcess == nil}
            if m.umapPreparation == .required {
                _ = try call("run_analysis",["method":"umap","parent":"All","features":features,"epochs":10,"limit":300],error:true)
                m.prepareUMAP()
                try wait {m.umapProcess == nil}
            }
            precondition(m.umapPreparation == .ready)
            let fit = try complete(call("run_analysis",["method":"umap","parent":"All","features":features,"epochs":10,"limit":300]))
            let view = try call("umap_view",["map_id":fit["map_id"]!,"run_id":id])
            precondition(view["backend"] as? String == FitDetails.adamBackend && view["n_jobs"] as? Int != nil)
            m.removeEmbedding(UUID(uuidString:fit["map_id"] as! String)!)
            try idle()
            print("Bundled umap-learn Adam OK")
        }
        if CommandLine.arguments.contains("--sheets") {
            _ = NSApplication.shared
            let win = NSWindow(contentRect:NSRect(x:-3000,y:0,width:700,height:500),styleMask:[.titled],backing:.buffered,defer:false)
            win.isReleasedWhenClosed = false
            // The MCP section scrolls vertically inside Settings. Check its
            // minimum width against the narrowest window minus its insets.
            let available:CGFloat = 540 - 2 * 24
            let settings = NSHostingView(rootView:MCPSettings(m:m,service:service)
                .frame(maxWidth:available))
            let size = settings.fittingSize
            precondition(size.width > 0 && size.width <= available && size.height.isFinite && size.height > 0,
                         "MCP settings do not fit the settings window: \(size)")
            m.workbenchWindow = win
            defer {win.close()}
            service.editing = true
            func review(_ name:String,_ args:MCPObject,approve:Bool = true) throws {
                let task = try call(name,args)
                guard task["state"] as? String == "awaiting_user",let sheet = win.attachedSheet else {throw Failure("Missing review")}
                win.endSheet(sheet,returnCode:approve ? .alertSecondButtonReturn : .alertFirstButtonReturn)
                try wait{win.attachedSheet == nil}
                try idle()
                let status = try call("task_status",["task_id":task["task_id"]!])
                guard status["state"] as? String == (approve ? "completed" : "cancelled") else {throw Failure("Review failed for "+name+" "+String(describing:status))}
            }
            let originalRuns = m.project.clusterRuns
            for bad in ["M1","M0","C1","M5"] {
                _ = try call("annotate_clusters",["run_id":id,"annotations":[["group":"M1","label":"A"],["group":bad,"label":"B"]]],error:true)
            }
            try review("annotate_clusters",annotations,approve:false)
            precondition(m.project.clusterRuns == originalRuns)
            try review("annotate_clusters",annotations)
            let annotated = try call("cluster_profiles",["run_id":id])["profiles"] as! [MCPObject]
            precondition(annotated[0]["annotation"] as? String == "CD8 T" && annotated[1]["annotation"] as? String == "待核对")
            let legend = try call("umap_view",["map_id":map.id.uuidString,"run_id":id])["legend"] as! [MCPObject]
            precondition(legend[0]["annotation"] as? String == "CD8 T")
            try review("annotate_clusters",["run_id":id,"annotations":[["group":"M2","label":""]]])
            precondition(m.project.clusterRuns?.first?.groupAnnotations == [0:"CD8 T"] && m.project.cluster?.id.uuidString == mergedID)
            precondition(m.project.clusterRuns?.first?.result == originalRuns?.first?.result)
            print("FlowSOM annotation approval, batch validation, readback and selective removal OK")
            let updates:MCPObject = ["assignments":[["tube":"T1","group":"Updated","subject":"S1"],["tube":"T2","group":"Model","subject":"S2"]]]
            try review("assign_groups",updates,approve:false)
            precondition(m.project.groupNames == doc.groupNames)
            try review("assign_groups",updates)
            precondition(m.project.groupNames == ["Updated","Model"])
            try review("create_cluster_gate",["run_id":mergedID,"groups":["M1","M2"],"name":"Retained"])
            try review("edit_gate",["operation":"create","tube":"T1","name":"Local","parent":"All","x":"FSC-A","y":"SSC-A","bounds":[0,50000,0,50000]])
            precondition(m.project.hasPopulation("Local",in:0) && !m.project.hasPopulation("Local",in:1))
            try review("edit_gate",["operation":"replace","tube":"T1","name":"Local","parent":"All","x":"FSC-A","y":"SSC-A","bounds":[0,90000,0,90000]])
            try review("edit_gate",["operation":"delete","tube":"T1","name":"Local"])
            let directory = URL(fileURLWithPath:CommandLine.arguments[1]).deletingLastPathComponent()
            let xlsx = directory.appendingPathComponent("Summary.xlsx")
            m.writeExcel(m.project.tables!,separate:false,url:xlsx)
            try idle()
            let data = try Data(contentsOf:xlsx)
            precondition(data.prefix(2) == Data([80,75]))
            let saved = directory.appendingPathComponent("Review.cytorhytm")
            m.savedURL = saved
            try review("save_project",[:])
            let beforeRemoval = try Project.open(saved)
            precondition(beforeRemoval.clusterRuns?.first?.displayGroup(0) == "M1 · CD8 T")
            precondition(beforeRemoval.embeddings?.count == 2 && beforeRemoval.tables?.count == 1)
            try review("delete_table",["table_id":table])
            try review("adjust_compensation",["source":"Blue-A","receiver":"Red-A","percent":0.5])
            _ = try call("cluster_profiles",["run_id":id],error:true)
            _ = try call("annotate_clusters",annotations,error:true)
            precondition(m.project.tables?.isEmpty == true && !m.project.hasPopulation("Local",in:0))
            m.undo();try idle()
            print("App confirmation, cancellation, sample assignments, membership, local gate CRUD, table removal, residual adjustment and stale rejection OK")
        }
        m.navigate(.umap);try idle()
        m.removeEmbedding(map.id);try idle()
        precondition(m.project.embeddings?.count == 1 && m.project.selectedEmbedding == second.id && m.linked?.index == 0)
        precondition(m.project.currentLayout.figures.count == 1 && m.project.cluster?.id.uuidString == mergedID)
        _ = try call("umap_view",["map_id":map.id.uuidString],error:true)
        m.removeEmbedding(second.id)
        precondition(m.project.embeddings == nil && m.linked == nil && m.project.currentLayout.figures.isEmpty)
        _ = try Project.validated(m.project)
        let saved = URL(fileURLWithPath:CommandLine.arguments[1]).deletingLastPathComponent().appendingPathComponent("MCP-\(UUID().uuidString).cytorhytm")
        try m.project.save(saved)
        let reopened = try Project.open(saved)
        precondition(reopened.embeddings == nil && reopened.clusterRuns?.count == 4 && reopened.gates == m.project.gates)
        service.names = true
        service.editing = true
        service.analysis = true
        m.lastSaved = m.project
        m.open(saved)
        try idle()
        precondition(service.ready && service.calls.isEmpty && m.cellSuggestions.isEmpty)
        precondition(service.names && service.analysis && service.editing)
        let afterSwitch = try call("list_samples")["samples"] as! [MCPObject]
        precondition(afterSwitch[0]["name"] as? String == "Tube A")
        let allEnabled = MCPService(defaults:defaults)
        precondition(allEnabled.names && allEnabled.analysis && allEnabled.editing)
        service.names = false
        _ = try call("task_status",["task_id":task["task_id"]!],error:true)
        m.newProject()
        precondition(m.frame == nil && service.ready)
        _ = try send("tools/list")
        _ = try call("list_samples",error:true)
        service.shutdown()
        let restored = MCPService(defaults:defaults,loadKey:{rotate in
            precondition(!rotate)
            return token
        })
        restored.restore(m)
        try wait{restored.ready || restored.problem != nil}
        precondition(!restored.names && restored.analysis && restored.editing)
        guard restored.ready && restored.port == port else {throw Failure("MCP restore failed")}
        _ = try send("initialize")
        m.open(URL(fileURLWithPath:CommandLine.arguments[1]))
        try idle()
        _ = try call("list_samples")
        restored.analysis = false
        restored.stop()
        let afterStop = MCPService(defaults:defaults)
        precondition(!afterStop.names && !afterStop.analysis && afterStop.editing)
        restored.editing = false
        let revoked = MCPService(defaults:defaults)
        precondition(!revoked.names && !revoked.analysis && !revoked.editing)
        restored.restore(m)
        precondition(!restored.enabled)
        print("UMAP deletion, project reset, authenticated reconnect, persistent permissions, saved startup and explicit off OK")
    }
}
