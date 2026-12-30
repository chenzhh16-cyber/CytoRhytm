import Foundation
import CoreGraphics

// Exercise the actual Workspace and bundled worker without a window or GPU.
// Input is the two-tube project from examples/make_workbench.py --with-time.
@main
enum MapSmoke {
    static func main() throws {
        signal(SIGPIPE,SIG_IGN)
        let checkUMAP = CommandLine.arguments.contains("--umap") || CommandLine.arguments.contains("--metal")
        let m = Workspace()
        defer {m.shutdownWorkers()}
        func ready() throws {
            // The first official fit can compile Numba kernels on this Mac.
            let timeout = Date().addingTimeInterval(m.training ? 180 : 60)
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
        let legacyJSON = #"{"indices":[0,1],"features":["Blue-A","Red-A"],"limit":1200,"parent":"All"}"#
        let legacyFit = try JSONDecoder().decode(FitOptions.self, from:Data(legacyJSON.utf8))
        let savedFit = try JSONDecoder().decode(FitOptions.self, from:JSONEncoder().encode(opts))
        guard legacyFit.effectiveLearningRate == 1, opts.learningRate == 1, savedFit == opts
        else {throw Failure("UMAP learning rate defaults and legacy projects")}
        var details = FitDetails(count:1200,available:2000,epochs:10,neighbors:15,seed:42,seconds:0,
                                 minDist:0.1,preprocessing:"fixture")
        let historical = details
        details.backend = FitDetails.adamBackend
        details.nJobs = 10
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
        var oldDoc = doc
        oldDoc.embeddings = [Embedding(id:run.id,options:opts,details:historical,fingerprints:doc.fingerprints,
                                       gates:doc.gates,xy:run.xy,keys:run.keys)]
        guard ExplorePlan(oldDoc,nil,opts,reuse:true).map == .train,
              ExplorePlan(doc,nil,opts,reuse:true).map == .reuse,
              historical.backendLabel == "MLX · Metal" else {throw Failure("UMAP reuse across backends")}
        doc.wspGroups = ["Both":doc.fingerprints]
        m.load(doc); try ready()
        let stats = m.frame!.samples.map(\.stats)
        m.assignSampleGroup(" Control ",to:[0,1])
        m.navigate(.umap); try ready()
        m.filterMap{$0.color = MapFilter.byGroup}; try ready()
        guard m.linked?.groupCounts(for:"Control").fitted == 1200, m.linked?.rows.colorScale == nil
        else {throw Failure("Pooled legend")}
        m.setGroupColor(0x9047C7,for:" Model "); try ready()
        m.setGroupColor(0x008874,for:"Empty"); try ready()
        m.assignSampleGroup("Model",to:[1]); try ready()
        func hasPixel(_ image:CGImage, _ rgb:UInt32) -> Bool {
            (image.dataProvider!.data! as Data).withUnsafeBytes { $0.bindMemory(to:UInt32.self).contains(rgb) }
        }
        guard let all = m.linked, hasPixel(all.left,0x9047C7),hasPixel(all.right,0x9047C7),
              all.groupPalette["Empty"] != nil,all.groupPalette["Control"] == LinkedMap.tubes[0]
        else {throw Failure("Group palette or stability")}
        m.setGroupColor(0xCA4521,for:"Model"); try ready()
        m.filterMap{$0.toggleGroup("Model")}; try ready()
        guard let focused = m.linked, hasPixel(focused.left,0xCA4521),hasPixel(focused.right,0xCA4521),
              hasPixel(focused.left,0xdce2e4), hasPixel(focused.right,0xdce2e4),
              !hasPixel(focused.left,LinkedMap.tubes[0]), focused.totals == all.totals,
              !focused.highlighting, focused.counts.isEmpty, focused.normalized == all.normalized,
              focused.brush(CGRect(x:0,y:0,width:1,height:1),original:false,run:run).allSatisfy({$0 == 1})
        else {throw Failure("Emphasis changed membership or used stale colors")}
        let encoded = try JSONEncoder().encode(m.mapFigure(run,filter:focused.filter))
        guard try JSONDecoder().decode(Figure.self,from:encoded).map?.filter == focused.filter
        else {throw Failure("Pinned emphasis lost")}
        m.filterMap{$0.color = ""; $0.toggleSample(0)}
        m.filterMap{$0.toggleSample(1)}; try ready()
        guard m.linked?.filter.emphasizedSamples == [0,1] else {throw Failure("Rapid multi-select")}
        m.filterMap{$0.toggleSample(0)}; try ready()
        guard let sample = m.linked, hasPixel(sample.left,LinkedMap.tubes[1]),
              !hasPixel(sample.left,LinkedMap.tubes[0]) else {throw Failure("Sample emphasis")}
        m.filterMap{$0.color = "Green-A"}; try ready()
        guard m.linked?.filter.emphasis == nil else {throw Failure("Stale sample emphasis")}
        m.filterMap{$0.emphasis = .intensity(2)}; try ready()
        guard let intensity = m.linked, hasPixel(intensity.left,0xdce2e4),
              hasPixel(intensity.right,0xdce2e4),intensity.totals == all.totals,
              m.project.embeddings == doc.embeddings else {throw Failure("Channel emphasis")}
        m.filterMap{$0.color = MapFilter.byGroup}; try ready()
        print("Empty groups, custom colors, multi-select, intensity and brush independence OK")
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
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        defer {try? FileManager.default.removeItem(at:folder)}
        let saved = folder.appendingPathComponent("fixture.cytorhytm")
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
        guard m.project.sampleGroups == nil, m.project.wspGroups == doc.wspGroups,
              m.project.groupPalette["Model"] == 0xCA4521 else {throw Failure("Empty or WSP groups")}
        let colors = m.project.groupPalette
        m.assignSampleGroup("Control",to:[0]); try ready()
        let order = m.project.orderedGroups
        guard !m.renameSampleGroup("Control",to:" Model "),
              m.renameSampleGroup("Control",to:" Z 对照 ") else {throw Failure("Rename group")}
        try ready()
        try m.project.save(saved)
        let renamed = try Project.open(saved)
        guard renamed.groupNames == ["Z 对照",""], renamed.groupPalette["Z 对照"] == colors["Control"],
              renamed.orderedGroups == order.map({$0 == "Control" ? "Z 对照" : $0}),
              renamed.comparisonNames(["Model","Z 对照"]) == ["Z 对照","Model"],
              renamed.wspGroups == doc.wspGroups else {throw Failure("Renamed group persistence")}
        guard m.renameSampleGroup("Z 对照",to:"Control") else {throw Failure("Restore group")}
        try ready()
        m.assignSampleGroup("",to:[0]); try ready()
        m.setGroupColor(nil,for:"Empty"); try ready()
        guard m.project.groupPalette["Empty"] == nil else {throw Failure("Delete empty group")}
        print("Legacy project, group edit, legend, brush, CSV, layout, cache, historical map and gate protection OK")
        m.navigate(.gating)
        let token = m.trainingBridge.ticket()
        let settings = AnalysisOptions(kind:.clusters,indices:[0,1],features:features,parent:"All",k:3,
                                       algorithm:"flowsom",side:4,epochs:3,perTube:200,stability:true)
        m.runExplore(settings,nil); try ready()
        guard let first = m.project.cluster, first.result.training == 400, first.result.agreement?.count == 2,
              first.result.rows.map(\.count) == m.frame?.samples.map({$0.stats[0].count})
        else {throw Failure("Full parent assignments")}
        guard first.options.metaMode == .standard, first.result.backend == "cytorhytm-online-som-consensus-v1"
        else {throw Failure("Default FlowSOM mode")}
        m.annotateGroup(first.id,0,"  示例  ")
        try m.project.save(saved)
        let annotated = try Project.open(saved)
        guard annotated.cluster?.displayGroup(0) == "M1 · 示例", annotated.cluster?.displayGroup(1) == "M2",
              annotated.cluster?.report == first.report else {throw Failure("Saved FlowSOM annotation")}
        m.annotateGroup(first.id,0," ")
        guard m.project.cluster == first else {throw Failure("Clear FlowSOM annotation")}
        var fast = first.options
        fast.metaMode = .fast
        guard ExplorePlan(m.project,fast,nil,reuse:true).clusters == .train else {throw Failure("Stale grid on mode switch")}
        let oldReport = try m.trainingBridge.analyze(m.project,fast,token)
        let legacy = ClusterRun(Report(options:settings,result:oldReport.result),m.project,name:"Legacy")
        let reopenedLegacy = try JSONDecoder().decode(ClusterRun.self,from:JSONEncoder().encode(legacy))
        guard reopenedLegacy.options.metaMode == .fast, oldReport.result.backend == "cytorhytm-online-som-average-v1",
              oldReport.result.model != first.result.model else { throw Failure("Legacy FlowSOM compatibility") }
        try verifyResultStore(m.project,m.frame!)
        var linkedDoc = m.project
        var currentMap = run
        currentMap.exclusions = linkedDoc.exclusions
        linkedDoc.embeddings = [currentMap]; linkedDoc.selectedEmbedding = currentMap.id
        var filter = PopulationFilter(x:features[0],y:features[1],marker:features[0])
        func population(_ prior:PopulationLink?) throws -> PopulationLink {
            try PopulationLink.make(linkedDoc,filter:filter,previous:prior,bridge:m.trainingBridge,token:token)
        }
        let base = try population(nil)
        filter.selectGroups([0])
        let selected = try population(base)
        let freshLink = try population(nil)
        let reused = base.normalized.withUnsafeBufferPointer { original in
            selected.normalized.withUnsafeBufferPointer { original.baseAddress == $0.baseAddress }
        }
        guard base.normalized.count == run.details.count, reused else {throw Failure("Coordinate reuse")}
        guard selected.mapped > 0, selected.highlighted == freshLink.highlighted,
              selected.preview == freshLink.preview, let a = selected.embedding?.dataProvider?.data,
              let b = freshLink.embedding?.dataProvider?.data, (a as Data) == (b as Data)
        else {throw Failure("Population selection did not refresh pixels")}
        var refit = distant
        refit.id = run.id
        refit.exclusions = linkedDoc.exclusions
        linkedDoc.embeddings = [refit]
        var replacement = try population(selected)
        guard replacement.normalized == auto else {throw Failure("Stale coordinates after refit")}
        try replacement.reframe(.full)
        guard replacement.normalized == full else {throw Failure("Stale coordinates after extent change")}
        print("Population coordinate reuse, highlights, refit and extent changes OK")
        m.recut(4); try ready()
        guard m.trainingBridge.ticket() == token, m.project.cluster?.options.k == 4, m.project.cluster?.options.metaMode == .standard,
              m.project.cluster?.result.nodes == first.result.nodes,
              m.project.cluster?.result.distances == first.result.distances else {throw Failure("Warm recut")}
        m.cancelTraining()
        guard m.trainingBridge.ticket() != token else {throw Failure("Idle worker release")}
        print("Bundled FlowSOM, full parent counts, stability, recut and worker reuse OK")
        m.refreshPopulation { $0.tube = 1; $0.selectGroups([1]); $0.marker = "Green-A" }
        try ready()
        guard let recut = m.population, let plot = recut.scatter else {throw Failure("Missing population view")}
        m.navigate(.umap); try ready()
        guard let before = m.linked else {throw Failure("Missing original map")}
        m.selectClustering(first.id); try ready()
        guard let changedMap = m.linked, m.project.cluster?.id == first.id,
              changedMap.clusterIDs == LinkedMap.match(run,first.result.assignments),
              changedMap.normalized.withUnsafeBufferPointer({ a in
                  before.normalized.withUnsafeBufferPointer { $0.baseAddress == a.baseAddress }
              }), changedMap.source.withUnsafeBytes({ a in
                  before.source.withUnsafeBytes { $0.baseAddress == a.baseAddress }
              }) else {throw Failure("Cluster change lost shared rows or reused the wrong labels")}
        m.selectClustering(recut.id)
        guard !m.calculations.active, m.linked?.left === before.left else {throw Failure("Cluster view cache")}
        m.navigate(.clusters)
        guard !m.calculations.active, m.population?.scatter === plot, m.population?.filter == recut.filter
        else {throw Failure("Population navigation lost filter or image")}
        m.selectClustering(first.id)
        guard !m.calculations.active, m.population?.id == first.id else {throw Failure("First population cache")}
        m.selectClustering(recut.id)
        guard !m.calculations.active, m.population?.scatter === plot else {throw Failure("Recut population cache")}
        m.navigate(.umap)
        guard !m.calculations.active, m.linked?.left === before.left else {throw Failure("Returning to UMAP")}
        print("Population filters, views and UMAP rows retained across tab and cluster changes")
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
        if checkUMAP {
            m.fitMap(fit); try ready()
            guard let fresh = m.project.embeddings?.last, fresh.options == fit,
                  fresh.details.usesAdam, fresh.details.nJobs != nil, fresh.details.`init` == "recursive",
                  fresh.details.optimizer == "adam", fresh.details.compatibilityLayout == false,
                  m.linked?.totals == [1:500], m.trainingIssue == nil, !m.editingExploration,
                  m.linked?.filter.extent == .automatic else {throw Failure("Spread retry or original tube IDs")}
            m.selectMap(CGRect(x:0,y:0,width:0.5,height:1)); try ready()
            let fitted = m.project.embeddings
            m.filterMap{$0.extent = .central95}; try ready()
            m.filterMap{$0.extent = .full}; try ready()
            guard m.project.embeddings == fitted, m.linked?.outside == 0,
                  m.linked?.totals == [1:500] else {throw Failure("Viewport changed source selection")}
            print("Adam spread 5, selected tube, brush and range changes OK")
            m.runExplore(settings,fit); try ready()
            guard let joint = m.population, let active = m.project.embeddings?.last, joint.mapped == 500
            else {throw Failure("Missing joint result")}
            m.navigate(.umap)
            guard !m.calculations.active, m.linked?.clusterIDs == joint.mapGroups,
                  m.linked?.totals == [1:500], active.id == m.project.selectedEmbedding
            else {throw Failure("Joint fit required another event lookup")}
            m.selectMap(CGRect(x:0,y:0,width:0.5,height:1)); try ready()
            m.navigate(.clusters)
            guard !m.calculations.active, m.population?.embedding === joint.embedding
            else {throw Failure("UMAP brush discarded population view")}
            print("Joint fit retained both views and brushed selection")
        }
        m.navigate(.clusters); try ready()
        try checkChanges(m,settings,saved,ready)
        m.navigate(.gating); try ready()
        let statOptions = AnalysisOptions(kind:.statistics,indices:[0,1],features:[],parent:"Region A",
                                          populations:["Region A"],methods:["count"])
        let cycleOptions = AnalysisOptions(kind:.cycle,indices:[0,1],features:["DNA-A"],parent:"All",confirmed:true)
        var adjustment = Adjustment(m.frame!.channels.filter{$0.role == "signal"}.map(\.name))
        adjustment.matrix[0][1] = 0.01
        var beforeFirstFit = m.project
        beforeFirstFit.embeddings = nil
        beforeFirstFit.residual = adjustment
        beforeFirstFit.keepResults(from:m.project)
        try beforeFirstFit.save(saved)
        guard try Project.open(saved).embeddings == m.project.embeddings else {
            throw Failure("Undo restored a different matrix into a saved map")
        }
        m.analyze(statOptions); try ready()
        m.analyze(cycleOptions); try ready()
        let stored = m.project
        guard let table = stored.currentTable, let cycle = stored.reportFor(.cycle),
              let maps = stored.embeddings, let originalCluster = stored.cluster else {throw Failure("Missing history")}
        var edit = stored
        edit.gates[0].bounds = [10000,35000,14000,46000]
        m.load(edit,edit:true); try ready()
        m.applyCleaning(stored.fingerprints[1],filter:AcquisitionFilter(channel:"Time",intervals:[[0,5]]))
        try ready()
        m.applyMatrix(adjustment); try ready()
        guard m.project.currentTable == table, m.project.reportFor(.cycle) == cycle,
              m.project.embeddings == maps, m.project.cluster == originalCluster,
              !maps[0].current(m.project), !originalCluster.current(m.project)
        else {throw Failure("Edits changed saved analyses")}
        m.navigate(.clusters); try ready()
        guard m.population?.scatter != nil, m.population?.embedding != nil else {throw Failure("Missing historical plots")}
        m.navigate(.umap); try ready()
        m.displayMap(0); try ready()
        guard m.linked?.clusterIDs == LinkedMap.match(maps[0],originalCluster.result.assignments)
        else {throw Failure("Changed historical labels")}
        if checkUMAP {
            m.recomputeMap(maps[1].id); try ready()
            guard let updated = m.project.embeddings, updated.count == maps.count + 1,
                  updated.dropLast().elementsEqual(maps), updated.last?.current(m.project) == true,
                  updated.last?.id != maps[1].id else {throw Failure("UMAP rerun replaced a saved map")}
        }
        m.navigate(.gating); try ready()
        m.analyze(statOptions); try ready()
        m.analyze(cycleOptions); try ready()
        guard m.project.tables?.count == 2, m.project.tables?.first == table,
              m.project.currentTable?.result != table.result, m.project.cycleResults.count == 2,
              m.project.cycleResults.first == cycle else {throw Failure("Rerun did not append")}
        m.selectTable(table.id); m.selectCycle(0)
        m.undo(); try ready()
        try m.project.save(saved)
        let reopened = try Project.open(saved)
        guard reopened == m.project, reopened.currentTable == table, reopened.reportFor(.cycle) == cycle,
              reopened.cycleResults.count == 2, reopened.tables?.count == 2,
              reopened.embeddings?.count == maps.count + (checkUMAP ? 1 : 0)
        else {throw Failure("History lost on undo or reopen")}
        let priorCSV = try DataExport(doc:reopened,frame:m.frame!,linked:nil).csv(.statistics)
        m.removeBranch("Region A"); try ready()
        try m.project.save(saved)
        let deleted = try Project.open(saved)
        guard !deleted.hasPopulation("Region A"), deleted.currentTable == table,
              try DataExport(doc:deleted,frame:m.frame!,linked:nil).csv(.statistics) == priorCSV
        else {throw Failure("Removing a gate changed the saved statistics export")}
        m.navigate(.umap); try ready()
        m.displayMap(1); try ready()
        guard m.linked?.index == 1, m.project.embeddings == reopened.embeddings else {
            throw Failure("Removing a parent hid its saved UMAP")
        }
        print("Saved results preserved across gate edits and deletion, cleaning, compensation, reruns, undo, reopen and CSV export")
        m.navigate(.gating); try ready()
        m.savedURL = saved
        let snapshot = m.project
        guard m.save(inBackground:true), m.savingProject else {throw Failure("Background save did not start")}
        try ready()
        guard !m.savingProject, !m.dirty else {throw Failure("Save did not commit")}
        m.newProject()
        m.open(saved); try ready()
        guard m.project == snapshot, m.savedURL == saved, !m.dirty else {throw Failure("Workspace reopen")}
        let transfer = try snapshot.package(in:folder,name:"Workspace")
        m.open(transfer.appendingPathComponent("Project.cytorhytm")); try ready()
        guard m.project == snapshot, m.savedURL == nil, m.dirty else {throw Failure("Package must open as a copy")}
        print("Workspace background save, full reopen and portable copy OK")
    }

    private static func verifyResultStore(_ original:Project, _ frame:Frame) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:root) }
        let project = root.appendingPathComponent("Analysis.cytorhytm")
        let local = ResultStore(root:root.appendingPathComponent("persistent"))
        let destination = ResultStore(root:root.appendingPathComponent("second-mac"))
        var doc = original
        guard let run = doc.cluster, let assignments = run.result.assignments, let map = doc.embeddings?.first
        else {throw Failure("Missing test results")}
        let gate = try run.membership("Frozen",groups:[0],doc:doc,frame:frame)
        doc.gates.append(gate)
        doc.gates.append(Gate(id:"Child",parent:"Frozen",kind:"rangeX",x:doc.x,y:doc.y,bounds:[0,1]))
        doc.focus = "Child"
        let inline = try JSONEncoder().encode(doc)
        try inline.write(to:project)
        guard try Project.open(project,store:local) == doc else {throw Failure("Legacy inline project")}
        try doc.save(project,store:local)
        let small = try Data(contentsOf:project)
        guard small.count < assignments.count, try Project.open(project,store:local) == doc else {
            throw Failure("Embedded data or failed restoration")
        }
        let inventory = try fm.contentsOfDirectory(atPath:local.root.path).filter({$0.hasSuffix(".bin")})
        let copy = root.appendingPathComponent("Copy.cytorhytm")
        try doc.save(copy,store:local)
        guard try fm.contentsOfDirectory(atPath:local.root.path).filter({$0.hasSuffix(".bin")}).sorted() == inventory.sorted()
        else {throw Failure("Duplicate result files")}
        let usage = try local.inventory(active:[],cacheRoot:nil)
        guard usage.rows.count == 2,
              usage.rows.allSatisfy({$0.found && $0.maps == doc.embeddings?.count && $0.clusters == doc.clusterRuns?.count}),
              usage.protected == (try doc.activeResultIDs()),
              usage.removable(Set(usage.rows.map(\.id))).isEmpty
        else {throw Failure("Incorrect UMAP or cluster references")}
        let disposable = root.appendingPathComponent("cache")
        try fm.createDirectory(at:disposable,withIntermediateDirectories:false)
        try Data([1]).write(to:disposable.appendingPathComponent("old.plot"))
        ReopenCache(project,workspace:root,root:disposable)!.trim(budget:0)
        guard try fm.contentsOfDirectory(atPath:disposable.path).isEmpty,
              try Project.open(copy,store:local) == doc else {throw Failure("Cache eviction reached results")}
        let package = try doc.package(in:root,name:"Transfer")
        let bundled = package.appendingPathComponent("Project.cytorhytm")
        let results = package.appendingPathComponent("Results")
        guard try fm.contentsOfDirectory(atPath:results.path).sorted() == inventory.sorted(),
              try fm.contentsOfDirectory(atPath:package.path).sorted() == ["Project.cytorhytm","Results"]
        else {throw Failure("Incomplete package or unexpected FCS")}
        do {
            _ = try Project.open(project,store:destination)
            throw Failure("A second Mac opened an unaccompanied manifest")
        } catch is ResultStore.Unavailable {}
        let partial = try Project.loadProject(project,store:destination,allowIncomplete:true)
        guard partial.incomplete, partial.project.cluster == nil, partial.project.embeddingIndex == nil,
              partial.project.gates == original.gates, partial.project.focus == "All",
              try Data(contentsOf:project) == small else {throw Failure("Unsafe partial recovery")}
        let imported = try Project.loadProject(bundled,store:destination)
        guard imported.portable, imported.project == doc, try Project.open(project,store:destination) == doc
        else {throw Failure("Portable results failed to install")}
        let ref = ResultStore.Reference(assignments)
        let file = local.root.appendingPathComponent(ref.sha256 + ".bin")
        var damaged = assignments
        damaged[0] ^= 1
        try damaged.write(to:file,options:.atomic)
        do {
            _ = try Project.open(project,store:local)
            throw Failure("Corrupt assignments accepted")
        } catch is ResultStore.Unavailable {}
        let kept = try Project.loadProject(project,store:local,allowIncomplete:true)
        guard kept.incomplete, kept.project.cluster == nil, kept.project.embeddings?.first == map,
              try Project.loadProject(project,store:local,recovery:results).project == doc
        else {throw Failure("Selective recovery or repair failed")}
        let blocked = ResultStore(root:project)
        do {
            try doc.save(project,store:blocked)
            throw Failure("Unexpected write to invalid results destination")
        } catch is CocoaError {}
        guard try Data(contentsOf:project) == small, try Project.open(copy,store:local) == doc else {
            throw Failure("Failed save damaged previous results")
        }
        print("Project bytes",inline.count,"→",small.count,"protected files",inventory.count,
              "deduplication, migration, recovery, atomic save and cache isolation OK")
    }

    private static func checkChanges(_ m:Workspace,_ settings:AnalysisOptions,_ saved:URL,
                                     _ ready:() throws -> Void) throws {
        guard let initial = m.project.cluster else {throw Failure("No clustering")}
        let maps = m.project.embeddings
        let map = m.project.embeddingIndex.flatMap {maps?[$0]}
        let original = m.project
        var extra = initial.options
        extra.sourceID = nil
        m.runExplore(extra, map?.current(original) == true ? map?.options : nil, reuse:true)
        guard !m.training, m.project == original else {throw Failure("Unchanged analysis repeated")}
        extra.markers = ["DNA-A"] + extra.features
        m.runExplore(extra,nil,reuse:true); try ready()
        guard let updated = m.project.cluster, updated.id != initial.id,
              updated.result.assignments == initial.result.assignments,
              updated.result.markerMedians?.map({Array($0.dropFirst())}) == initial.result.markerMedians,
              updated.result.heat?.map({Array($0.dropFirst())}) == initial.result.heat
        else {throw Failure("Profile update changed existing results")}
        var changed = extra
        changed.seed = 110
        guard ExplorePlan(m.project,changed,nil,reuse:true).clusters == .train,
              ExplorePlan(m.project,extra,nil,reuse:false).clusters == .train
        else {throw Failure("Unsafe reuse")}
        m.refreshPopulation { $0.tube = 1; $0.selectGroups([0,2]) }; try ready()
        m.mergeClusters(); try ready()
        guard let merged = m.project.cluster, merged.options.sourceID == updated.id,
              merged.options.mergedGroups == [0,2], merged.options.k == updated.options.k-1,
              merged.result.agreement == nil, merged.result.nodes == updated.result.nodes,
              merged.result.distances == updated.result.distances, merged.result.markerMedians != nil,
              m.project.clusterRuns?.contains(updated) == true, m.population?.filter.groups == [0],
              m.population?.filter.tube == 1, let prior = updated.result.assignments,
              let output = merged.result.assignments, output.count == prior.count
        else {throw Failure("Merge changed source, nodes or filters")}
        let old = prior.withUnsafeBytes {Array($0.bindMemory(to:UInt32.self))}
        let new = output.withUnsafeBytes {Array($0.bindMemory(to:UInt32.self))}
        for i in old.indices {
            let expected = i % 3 != 2 ? old[i] : old[i] == 2 ? 0 : old[i] > 2 ? old[i]-1 : old[i]
            guard new[i] == expected else {throw Failure("Incorrect merged event")}
        }
        var recut = extra
        recut.k = merged.options.k + 1; recut.stability = false
        m.runExplore(recut,map?.current(original) == true ? map?.options : nil,reuse:true); try ready()
        guard let cut = m.project.cluster, cut.options.sourceID == merged.id, cut.options.mergedGroups == nil,
              cut.result.assignments == updated.result.assignments, cut.result.markerMedians == updated.result.markerMedians,
              cut.result.heat == updated.result.heat, m.project.embeddings == maps
        else {throw Failure("Changing K retrained the SOM or UMAP")}
        var km = settings
        km.algorithm = "kmeans"; km.stability = false
        m.runExplore(km,nil); try ready()
        m.refreshPopulation {$0.selectGroups([0,1,2])}; try ready()
        m.mergeClusters(); try ready()
        guard let single = m.project.cluster, single.options.k == 1,
              single.result.rows.allSatisfy({$0.sizes == [$0.count]}),
              single.result.markerMedians?.first?.count == settings.features.count
        else {throw Failure("K-means merge to one group")}
        try m.project.save(saved)
        guard try Project.open(saved) == m.project else {throw Failure("Merged results lost on reopen")}
        m.selectClustering(initial.id); try ready()
        guard m.project.cluster == initial else {throw Failure("Original result was modified")}
        print("Profile update, FlowSOM and K-means merges, automatic reuse, exact event IDs and reopen OK")
    }
}
