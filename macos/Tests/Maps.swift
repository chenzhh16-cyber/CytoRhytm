import Foundation
import CoreGraphics

// Exercise the actual Workspace and bundled worker without a window or GPU.
// Input is the two-tube project from examples/make_workbench.py --with-time.
@main
enum MapSmoke {
    static func main() throws {
        signal(SIGPIPE,SIG_IGN)
        let m = Workspace()
        defer {m.shutdownWorkers()}
        func ready() throws {
            let timeout = Date().addingTimeInterval(60)
            while m.busy != nil || m.training || m.calculations.active {
                guard Date() < timeout else {throw Failure("Map test timed out")}
                RunLoop.current.run(until:Date().addingTimeInterval(0.01))
            }
            if let message = m.failure {throw Failure(message)}
        }
        var doc = try Project.open(URL(fileURLWithPath:CommandLine.arguments[1]))
        guard doc.sampleGroups == nil, doc.paths.count == 2 else {throw Failure("Legacy project")}
        let features = ["Blue-A","Red-A","Green-A"]
        let opts = FitOptions(indices:[0,1],features:features,limit:1200,parent:"All")
        let details = FitDetails(count:1200,available:2000,epochs:10,neighbors:15,seed:42,seconds:0,
                                 minDist:0.1,preprocessing:"fixture")
        var xy = [Float](), keys = [UInt32]()
        for tube in 0...1 {
            for row in 0..<600 {
                keys += [UInt32(tube),UInt32(row)]
                xy += [Float(row%30), Float(row/30 + 20*tube)]
            }
        }
        let run = Embedding(id:UUID(),options:opts,details:details,fingerprints:doc.fingerprints,
                            gates:doc.gates,xy:xy.withUnsafeBytes{Data($0)},keys:keys.withUnsafeBytes{Data($0)})
        for i in 0..<20 {xy[2*i] = i.isMultiple(of:2) ? -500 : 500}
        let distant = Embedding(id:UUID(),options:opts,details:details,fingerprints:doc.fingerprints,
                                gates:doc.gates,xy:xy.withUnsafeBytes{Data($0)},keys:run.keys)
        let full = try LinkedMap.normalize(distant,extent:.full)
        let auto = try LinkedMap.normalize(distant,extent:.automatic)
        guard full.allSatisfy({(0...1).contains($0.x)}),
              auto.filter({!(0...1).contains($0.x)}).count == 20,
              auto[1199].y-auto[30].y > 0.85, full[1199].y-full[30].y < 0.05,
              try LinkedMap.normalize(run,extent:.automatic) == LinkedMap.normalize(run,extent:.full)
        else {throw Failure("Automatic framing or full range")}
        let parent = FitOptions(indices:[0,1],features:features,limit:1200,parent:"Region A")
        doc.gates[0].bounds = [-1e6,1e6,-1e6,1e6]
        doc.gates[0].freezeAxes(doc.scales)
        let another = Embedding(id:UUID(),options:parent,details:details,fingerprints:doc.fingerprints,
                                gates:doc.gates,xy:run.xy,keys:run.keys)
        doc.embeddings = [run,another]; doc.selectedEmbedding = run.id
        doc.wspGroups = ["Both":doc.fingerprints]
        m.load(doc); try ready()
        let stats = m.frame!.samples.map(\.stats)
        m.assignSampleGroup(" Control ",to:[0,1])
        m.navigate(.umap); try ready()
        m.filterMap{$0.color = MapFilter.byGroup}; try ready()
        guard m.linked?.groupCounts(for:"Control").fitted == 1200, m.linked?.rows.colorScale == nil
        else {throw Failure("Pooled legend")}
        m.assignSampleGroup("Model",to:[1]); try ready()
        m.filterMap{$0.group = "Model"; $0.zoomed = true}; try ready()
        m.selectMap(CGRect(x:0,y:0,width:1,height:1)); try ready()
        guard let map = m.linked, map.selectedTubes == [1], map.groupCounts(for:"Model").selected == 600,
              map.groupCounts(for:"Control").selected == 0,
              m.frame?.samples.map(\.stats) == stats else {throw Failure("Group brush or gate counts")}
        let csv = try DataExport(doc:m.project,frame:m.frame!,linked:map).csv(.umap)
        guard String(decoding:csv,as:UTF8.self).split(separator:"\n").count == 601 else {throw Failure("Group CSV")}
        m.pinCurrentMap()
        m.navigate(.layout); try ready()
        let figure = m.project.currentLayout.figures[0]
        guard figure.map?.legendSlots == 1, m.layouts[figure.id]?.count == 600,
              m.layouts[figure.id]?.mapCounts?.selected == 600 else {throw Failure("Group layout")}
        let saved = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".cytorhytm")
        defer {try? FileManager.default.removeItem(at:saved)}
        try m.project.save(saved)
        guard try Project.open(saved) == m.project else {throw Failure("Group persistence")}
        m.navigate(.umap)
        guard m.linked?.left === map.left, m.linked?.filter == map.filter, !m.calculations.active
        else {throw Failure("Navigation did not reuse rendered map")}
        m.displayMap(1); try ready()
        guard another.current(m.project), let original = m.linked else {throw Failure("Initial parent")}
        m.navigate(.gating)
        var updated = m.project
        updated.gates[0].bounds = [10000,55000,14000,63000]
        m.load(updated,edit:true); try ready()
        m.navigate(.umap)
        guard !another.current(m.project), m.linked?.left === original.left, !m.training
        else {throw Failure("Parent edit invalidated frozen coordinates")}
        m.displayMap(0)
        guard m.linked?.left === map.left else {throw Failure("Per-embedding cache")}
        m.navigate(.gating)
        var changed = m.project
        changed.exclusions = [doc.fingerprints[0]:AcquisitionFilter(channel:"Time",intervals:[[0.1,0.2]])]
        m.load(changed,edit:true); try ready()
        m.navigate(.umap); try ready()
        guard !run.current(m.project), m.linked?.left === map.left else {throw Failure("Missing historical map")}
        let beforeGate = m.project
        m.saveMapSelection("Invalid")
        guard m.project == beforeGate, m.busy == nil else {throw Failure("Historical brush created a gate")}
        m.filterMap{$0.color = "Red-A"; $0.group = nil; $0.tube = 0; $0.zoomed = false}; try ready()
        guard m.linked?.rows.colorScale?.channel == "Red-A", m.project.embeddings?[0].xy == run.xy,
              !m.training else {throw Failure("Historical recoloring")}
        m.assignSampleGroup("",to:[0,1]); try ready()
        guard m.project.sampleGroups == nil, m.project.wspGroups == doc.wspGroups else {throw Failure("WSP groups")}
        print("Legacy project, group edit, legend, brush, CSV, layout, cache, historical map and gate protection OK")
        m.navigate(.gating)
        let token = m.trainingBridge.ticket()
        let settings = AnalysisOptions(kind:.clusters,indices:[0,1],features:features,parent:"All",k:3,
                                       algorithm:"flowsom",side:4,epochs:3,perTube:200,stability:true)
        m.runExplore(settings,nil); try ready()
        guard let first = m.project.cluster, first.result.training == 400, first.result.agreement?.count == 2,
              first.result.rows.map(\.count) == m.frame?.samples.map({$0.stats[0].count})
        else {throw Failure("Full parent assignments")}
        m.recut(4); try ready()
        guard m.trainingBridge.ticket() == token, m.project.cluster?.options.k == 4,
              m.project.cluster?.result.nodes == first.result.nodes,
              m.project.cluster?.result.distances == first.result.distances else {throw Failure("Warm recut")}
        m.cancelTraining()
        guard m.trainingBridge.ticket() != token else {throw Failure("Idle worker release")}
        print("Bundled FlowSOM, full parent counts, stability, recut and worker reuse OK")
        m.navigate(.umap); try ready()
        let prior = m.project, image = m.linked?.left
        var fit = FitOptions(indices:[1],features:features,limit:500,parent:"All",epochs:1,spread:5)
        m.editingExploration = true
        m.fitMap(fit)
        do {try ready()} catch where m.failure != nil {}
        guard m.trainingIssue != nil, m.failure != nil, m.project == prior, m.linked?.left === image,
              m.editingExploration else {throw Failure("Missing UMAP error or lost previous result")}
        m.failure = nil
        fit.epochs = 20
        m.fitMap(fit); m.cancelTraining(); try ready()
        guard m.project == prior, m.linked?.left === image else {throw Failure("Cancel lost the map")}
        print("Automatic framing, training failure and cancellation retain the map OK")
        if CommandLine.arguments.contains("--metal") {
            m.fitMap(fit); try ready()
            guard let fresh = m.project.embeddings?.last, fresh.options == fit,
                  m.linked?.totals == [1:500], m.trainingIssue == nil, !m.editingExploration,
                  m.linked?.filter.extent == .automatic else {throw Failure("Spread retry or original tube IDs")}
            m.selectMap(CGRect(x:0,y:0,width:0.5,height:1)); try ready()
            let fitted = m.project.embeddings
            m.filterMap{$0.extent = .central95}; try ready()
            m.filterMap{$0.extent = .full}; try ready()
            guard m.project.embeddings == fitted, m.linked?.outside == 0,
                  m.linked?.totals == [1:500] else {throw Failure("Viewport changed source selection")}
            print("Metal spread 5, selected tube, brush and range changes OK")
        }
    }
}
