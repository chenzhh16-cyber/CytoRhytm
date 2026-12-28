import Foundation

@main
enum Smoke {
    static func main() throws {
        signal(SIGPIPE, SIG_IGN)
        let args = CommandLine.arguments
        guard args.count > 3, ["unmixed","already","raw","embedded"].contains(args[2]) else {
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
              f.pointCount == f.count, f.histogram.reduce(0,+) == f.count else {
            throw Failure("Append order, session transfer or edge counts")
        }
        d = f.applying(to: d)
        print("Cancel + restart OK", f.count, f.channels.count, d.x, d.y)
        // The tiny calibration fixture occupies a fraction of the instrument
        // range. Exercise nonempty gates using the full observed range.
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
        try b.export(restored, to:folder.appendingPathComponent("CSV"), newToken)
        d.focus = "Quad"
        d.deleteBranch("Box")
        guard d.gates.map(\.id) == ["Ellipse","X","Y","Lasso"], d.focus == "All" else { throw Failure("branch") }
        print("Reopen, toggle, export, branch OK")
    }
}
