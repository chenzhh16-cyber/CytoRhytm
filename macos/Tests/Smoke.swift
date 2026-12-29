import Foundation

@main
enum Smoke {
    static func main() throws {
        signal(SIGPIPE, SIG_IGN)
        let args = CommandLine.arguments
        guard args.count > 3, ["auto","unmixed","already","raw","embedded"].contains(args[2]) else {
            throw Failure("Usage: BridgeTest new-folder mode sample.fcs [sample.fcs]")
        }
        let folder = URL(fileURLWithPath: args[1])
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let b = Bridge()
        defer { b.shutdown() }
        var d = Project()
        d.paths = args.dropFirst(3).map { URL(fileURLWithPath: $0).path }
        d.mode = args[2]
        let first = d, start = b.ticket()
        b.queue.async { _ = try? b.render(first, start) }
        Thread.sleep(forTimeInterval: 0.06)
        b.cancel()
        b.queue.sync {}
        let imported = Bridge(background:true)
        defer { imported.shutdown() }
        var firstTube = d
        firstTube.paths = Array(d.paths.prefix(1))
        let seed = try imported.render(firstTube, imported.ticket())
        firstTube = seed.applying(to:firstTube)
        firstTube.paths = d.paths
        let appended = try imported.appendBatch(firstTube,imported.ticket())
        b.adoptWorkspaceSession(from:imported)
        imported.cancel()
        let token = b.ticket()
        guard token != start else { throw Failure("cancel") }
        let f = try b.render(d, token)
        guard f.samples.map(\.sha) == (seed.samples + appended).map(\.sha),
              f.pointCount == f.count, f.histogram.reduce(0,+) == f.visibleCount(histogram:true) else {
            throw Failure("Append order, session transfer or visible bins")
        }
        d = f.applying(to: d)
        print("Cancel + restart OK", f.count, f.channels.count, d.x, d.y)
        if d.mode == "auto" {
            guard Project().mode == "auto",
                  Channel(name:"Comp-PE-A",marker:"",role:"signal",compensated:true).label == "Comp-PE-A"
            else {throw Failure("Automatic import default or duplicated Comp- prefix")}
            for i in d.paths.indices {
                var doc = d
                doc.selected = i
                let view = try b.render(doc,token)
                let sample = view.samples[i]
                guard let applied = sample.compensated, let decision = sample.automatic,
                      (decision == "embedded") == (sample.matrixSource == "embedded"),
                      view.channels.allSatisfy({ c in
                          let expected = applied.contains(c.name) ? "Comp-" + c.name : c.name
                          return c.displayName == expected && c.label.contains(expected) && c.id == c.name
                      }) else {throw Failure("Incorrect compensation label")}
                print("Automatic",decision,view.channels.filter{$0.compensated == true}.map(\.displayName))
                if !applied.isEmpty {
                    doc.tubeModes = [sample.sha:"raw"]
                    doc.schema = 9
                    let override = folder.appendingPathComponent("override.cytorhytm")
                    try doc.save(override)
                    let loaded = try Project.open(override)
                    let raw = try b.render(loaded,token)
                    guard loaded == doc, raw.channels.allSatisfy({$0.displayName == $0.name}),
                          raw.samples[i].matrixSource == "none",
                          raw.samples.indices.allSatisfy({$0 == i || raw.samples[$0].compensated == f.samples[$0].compensated})
                    else {throw Failure("Per-tube compensation override")}
                }
            }
        }
        // Exercise nonempty gates using the full observed range.
        d.fullRange = true
        let full = try b.render(d, token)
        let a = full.axes[0], y = full.axes[1]
        let box = Gate(id:"Box", parent:"All", kind:"rectangle", x:d.x, y:d.y,
                       bounds:[a.value(0.08),a.value(0.82),y.value(0.05),y.value(0.76)])
        func add(_ g: Gate, _ i: Int = 0) throws {
            let n = try b.preview(d, g, token)[i]
            d.gates.append(g); d.focus = g.id
            let current = try b.render(d, token)
            guard n == current.count else { throw Failure("preview mismatch") }
            print(g.kind, n)
        }
        try add(box)
        let poly = Gate(id:"Poly", parent:"Box", kind:"polygon", x:d.x, y:d.y,
                        vertices:[[a.value(0.03),y.value(0.02)], [a.value(0.9),y.value(0.07)],
                                  [a.value(0.5),y.value(0.85)], [a.value(0.1),y.value(0.6)]])
        try add(poly)
        let signals = f.channels.filter { $0.role == "signal" }
        guard signals.count >= 2 else { throw Failure("Test fixture must have two signal channels") }
        d.x = signals[0].name; d.y = signals[1].name
        let axes = try b.render(d, token).axes
        try add(Gate(id:"Quad", parent:"Poly", kind:"quadrant", x:d.x, y:d.y, region:"Q2",
                     cuts:axes.map { $0.value(0.5) }), 1)
        d.x = f.x; d.y = f.y
        for (name, kind, bounds) in [
            ("Ellipse","ellipse",box.bounds!), ("X","rangeX",Array(box.bounds![0...1])),
            ("Y","rangeY",Array(box.bounds![2...3]))
        ] {
            d.focus = "All"
            try add(Gate(id:name,parent:"All",kind:kind,x:d.x,y:d.y,bounds:bounds))
        }
        d.focus = "All"
        let r = box.bounds!
        try add(Gate(id:"Lasso", parent:"All", kind:"lasso", x:d.x, y:d.y,
                     vertices:[[r[0],r[2]],[r[0],r[3]],[r[1],r[3]],[r[1],r[2]]]))
        let old = try b.render(d, token)
        for sample in old.samples {
            guard sample.stats.first(where:{ $0.id == "Box" })?.count == sample.stats.last?.count else {
                throw Failure("Equivalent outlines disagree")
            }
        }
        d.density.toggle()
        let url = folder.appendingPathComponent("test.cytorhytm")
        try d.save(url)
        b.cancel(); b.queue.sync {}
        let newToken = b.ticket()
        let restored = try Project.open(url)
        let frame = try b.render(restored, newToken)
        guard restored == d, frame.samples.map(\.stats) == old.samples.map(\.stats),
              frame.points == old.points else { throw Failure("reopen mismatch") }
        try verifyReopen(restored,url:url,reference:frame)
        try verifyInventory(restored)
        try b.export(restored, to:folder.appendingPathComponent("CSV"), newToken)
        if ProcessInfo.processInfo.environment["CYTO_HANDOFF"] == "1" {
            try verifyHandoff(b, restored, signals.map(\.name), folder, newToken)
        }
        d.focus = "Quad"
        d.deleteBranch("Box")
        guard d.gates.map(\.id) == ["Ellipse","X","Y","Lasso"], d.focus == "All" else { throw Failure("branch") }
        print("Reopen, toggle, export, branch OK")
    }

    // Opt in with a multi-tube dataset and a Metal device. Leave the original
    // binary results alongside the bundle for independent R and Python checks.
    static func verifyHandoff(_ bridge:Bridge, _ project:Project, _ features:[String],
                              _ folder:URL, _ token:Int) throws {
        var doc = project
        let indices = Array(doc.paths.indices)
        let fit = FitOptions(indices:indices,features:features,limit:8000,parent:"All",epochs:30)
        let map = try bridge.fit(doc,fit,token)
        let options = AnalysisOptions(kind:.clusters,indices:indices,features:features,parent:"All",
                                      k:4,algorithm:"kmeans",epochs:10,limit:10000)
        let cluster = ClusterRun(try bridge.analyze(doc,options,token),doc,name:"Reference")
        doc.embeddings = [map]; doc.selectedEmbedding = map.id
        doc.clusterRuns = [cluster]; doc.selectedCluster = cluster.id
        doc.sampleGroups = [doc.fingerprints[0]:"对照, A"]
        doc.biologicalIDs = [doc.fingerprints[0]:"001"]
        let target = folder.appendingPathComponent("R Python")
        try bridge.handoff(doc,to:target,token)
        try map.keys.write(to:folder.appendingPathComponent("keys.u32"))
        try map.xy.write(to:folder.appendingPathComponent("xy.f32"))
        try cluster.result.assignments!.write(to:folder.appendingPathComponent("labels.u32"))
        do {
            try bridge.handoff(doc,to:target,token)
            throw Failure("Replaced an existing export")
        } catch CocoaError.fileWriteFileExists {}
        doc.exclusions = [doc.fingerprints[0]:AcquisitionFilter(channel:nil,intervals:[])]
        let stale = HandoffSelection(doc)
        guard stale.omitted == ["umap","cluster"], stale.umap == nil, stale.cluster == nil else {
            throw Failure("Export mixed stale analysis with current gates")
        }
        print("R / Python bundle, no overwrite and stale analysis exclusion OK")
    }

    static func verifyReopen(_ project: Project, url: URL, reference: Frame) throws {
        let root = url.deletingLastPathComponent().appendingPathComponent("reopen")
        let files = FileManager.default
        func fresh(_ doc: Project, saving: Bool = false) throws -> Frame {
            let work = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            let engine = Bridge(gateStore:work)
            defer { engine.shutdown(); try? files.removeItem(at:work) }
            let cache = ReopenCache(url,workspace:work,root:root)!
            if saving {
                let frame = try engine.render(doc,engine.ticket())
                cache.store(doc,frame:frame)
                return frame
            }
            return try cache.reopen(doc,bridge:engine,token:engine.ticket())
        }
        func check(_ frame: Frame, hit: Bool, line: Int = #line) throws {
            guard (frame.pointToken == nil) == hit, frame.points == reference.points,
                  frame.histogram == reference.histogram,
                  frame.samples.map(\.stats) == reference.samples.map(\.stats) else {
                throw Failure("Reopen at line \(line), expected hit \(hit), actual \(frame.pointToken == nil), points equal \(frame.points == reference.points)")
            }
        }
        try check(fresh(project,saving:true),hit:false)
        try check(fresh(project),hit:true)
        let entries = try files.contentsOfDirectory(at:root,includingPropertiesForKeys:nil)
        let masks = entries.filter { $0.pathExtension == "masks" }
        guard masks.count == project.paths.count, let plot = entries.first(where:{$0.pathExtension == "plot"})
        else { throw Failure("Missing saved snapshots") }
        try Data([1,2,3]).write(to:masks[0],options:.atomic)
        try check(fresh(project),hit:true)
        guard try Data(contentsOf:masks[0]).count > 32 else { throw Failure("Mask was not rebuilt") }
        try Data([0]).write(to:plot,options:.atomic)
        try check(fresh(project),hit:false)
        try check(fresh(project),hit:true)
        var changed = project
        changed.ranges = [project.x:[0,1]]
        guard try fresh(changed).pointToken != nil else { throw Failure("Stale plot range") }
        var missing = changed
        missing.paths[0] = root.appendingPathComponent("missing.fcs").path
        do {
            _ = try fresh(missing)
            throw Failure("Cached plot bypassed source verification")
        } catch is AnalysisFailure {}
        if project.paths.count > 1 {
            var replaced = changed
            replaced.paths.swapAt(0,1)
            do {
                _ = try fresh(replaced)
                throw Failure("Cached plot bypassed FCS fingerprint verification")
            } catch let error as AnalysisFailure {
                guard error.localizedDescription.contains("指纹") else { throw error }
            }
        }
        ReopenCache(url,workspace:root,root:root)!.trim(budget:0)
        guard try files.contentsOfDirectory(atPath:root.path).isEmpty else { throw Failure("Cache eviction") }
        print("Cross-process plot, masks, corruption, invalidation, FCS checks and eviction OK")
    }
    static func verifyInventory(_ project:Project) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at:root,withIntermediateDirectories:false)
        defer {try? fm.removeItem(at:root)}
        let store = ResultStore(root:root.appendingPathComponent("store"))
        let cache = root.appendingPathComponent("cache")
        let trash = root.appendingPathComponent("test-trash")
        let a = root.appendingPathComponent("A.cytorhytm")
        let b = root.appendingPathComponent("B.cytorhytm")
        let duplicate = root.appendingPathComponent("C.cytorhytm")
        func scan(_ active:Set<String> = []) throws -> DataInventory {
            try store.inventory(active:active,cacheRoot:cache)
        }
        guard try scan().rows.isEmpty else {throw Failure("New store is not empty")}
        try fm.createDirectory(at:trash,withIntermediateDirectories:false)
        try fm.createDirectory(at:cache,withIntermediateDirectories:false)
        try Data(count:17).write(to:cache.appendingPathComponent("old.plot"))
        try Data(count:10).write(to:cache.appendingPathComponent("unrelated.txt"))
        var first = project
        let sha = first.fingerprints[0]
        first.gates.append(Gate(id:"Shared",parent:"All",kind:"membership",x:first.x,y:first.y,
                                members:[sha:Data(repeating:1,count:100)]))
        var second = first
        second.gates.append(Gate(id:"Exclusive",parent:"All",kind:"membership",x:first.x,y:first.y,
                                 members:[sha:Data(repeating:2,count:50)]))
        try first.save(a,store:store)
        try second.save(b,store:store)
        try fm.copyItem(at:b,to:duplicate)
        let both = try scan()
        guard both.rows.count == 2, both.resultBytes == 150, both.cacheBytes == 17,
              both.rows.allSatisfy(\.found), both.removable(Set(both.rows.map(\.id))).isEmpty,
              let key = both.rows.first(where:{$0.url?.lastPathComponent == b.lastPathComponent})?.id
        else {throw Failure("Incorrect reference or usage counts")}
        try fm.removeItem(at:b)
        let missing = try scan()
        let selected: Set<String> = [key]
        let eligible = missing.removable(selected)
        guard missing.bytes(eligible) == 50,
              try scan(second.activeResultIDs()).removable(selected).isEmpty else {
            throw Failure("Current or shared results are not protected")
        }
        try store.register(duplicate)
        do {
            try store.moveResults(eligible,selected:selected,active:[]) { _ in throw Failure("Unexpected move") }
            throw Failure("Stale selection was allowed")
        } catch ResultStore.InventoryError.changed {}
        try fm.removeItem(at:duplicate)
        let orphaned = try scan()
        let keys = Set(orphaned.rows.filter{!$0.found}.map(\.id))
        guard orphaned.removable(selected).isEmpty, orphaned.removable(keys) == eligible else {
            throw Failure("Shared missing references")
        }
        try store.moveResults(eligible,selected:keys,active:[]) { file in
            try fm.moveItem(at:file,to:trash.appendingPathComponent(file.lastPathComponent))
        }
        guard try scan().resultBytes == 100, try Project.open(a,store:store) == first,
              try fm.contentsOfDirectory(atPath:trash.path).count == 1 else {throw Failure("Wrong file removed")}
        var revision = first
        revision.gates[revision.gates.count-1].members = [sha:Data(repeating:3,count:75)]
        try revision.save(a,store:store)
        try first.save(a,store:store)
        let loose = try scan()
        guard let old = loose.rows.first(where:{$0.url == nil}), loose.resultBytes == 175,
              loose.bytes(loose.removable([old.id])) == 75 else {
            throw Failure("Overwritten project still protected unreferenced results")
        }
        print("Manual cleanup, duplicate registration, shared data, stale selection and active project protection OK")
    }
}
