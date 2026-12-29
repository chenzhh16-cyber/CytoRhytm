import Foundation
import Darwin

private struct ToolInput: Encodable {
    let write: (Encoder) throws -> Void
    func encode(to encoder: Encoder) throws { try write(encoder) }
}

private struct Request: Encodable {
    let `protocol` = 2
    let serial: Int
    let command: String
    let project: Project
    let draft: Gate?
    let options: FitOptions?
    let color: String?
    let analysis: AnalysisOptions?
    let adjustment: Adjustment?
    var sheets: [String]?
    var separate: Bool?
    var workspacePath, sampleFolder: String?
    var prototype: SOMModel?
    var wspProgress: Bool?
    var analysisProgress: Bool?
    var pointTokens: [String]?
    var selectedOnly: Bool?
    var toolInput: ToolInput?
}
struct WSPProgress: Decodable {
    enum Stage: String, Decodable { case read, prepare, gates }
    let stage: Stage
    let current, total: Int
}
struct AnalysisProgress: Decodable {
    let stage: String
    var current, total, run, runs: Int?

    var fraction: Double? {
        guard let current, let total, total > 0, (0...total).contains(current) else { return nil }
        return Double(current) / Double(total)
    }
}
private struct Response: Decodable {
    let `protocol`, serial: Int
    let error: String?
    let counts: [Int]?
    let progress: AnalysisProgress?
}
struct LinkedRows {
    let points: Data
    let colorScale: MapColorScale?
}

// The sheet and worker inspect the same immutable project. Never fall back to
// a different analysis if the selected run no longer matches the panel.
struct HandoffSelection {
    let umap: Embedding?
    let cluster: ClusterRun?
    let omitted: [String]

    init(_ doc: Project) {
        func matches(_ indices: [Int], _ fingerprints: [String], _ parent: String) -> Bool {
            !indices.isEmpty && indices.count == fingerprints.count &&
            zip(indices, fingerprints).allSatisfy { i, sha in
                doc.paths.indices.contains(i) && doc.fingerprints.indices.contains(i) &&
                doc.fingerprints[i] == sha && doc.hasPopulation(parent, in:i)
            }
        }
        let map = doc.embeddingIndex.flatMap { doc.embeddings?[$0] }
        let run = doc.cluster
        var skipped = [String]()
        if let map, doc.selectedEmbedding == nil || doc.selectedEmbedding == map.id,
           matches(map.options.indices, map.fingerprints, map.options.parent), map.current(doc) {
            umap = map
        } else {
            umap = nil
            if map != nil || doc.selectedEmbedding != nil { skipped.append("umap") }
        }
        if let run, doc.selectedCluster == nil || doc.selectedCluster == run.id,
           run.options.kind == .clusters, run.parents.count == run.options.indices.count,
           matches(run.options.indices, run.fingerprints, run.options.parent), run.current(doc) {
            cluster = run
        } else {
            cluster = nil
            if run != nil || doc.selectedCluster != nil { skipped.append("cluster") }
        }
        omitted = skipped
    }
}

private struct HandoffMetadata: Encodable {
    struct MapInfo: Encodable {
        let id: UUID, options: FitOptions, details: FitDetails, fingerprints: [String]
    }
    struct ClusterInfo: Encodable {
        let id: UUID, name: String, options: AnalysisOptions, fingerprints: [String]
    }
    let groups: [String], biologicalIDs: [String], omitted: [String]
    var umap: MapInfo?
    var cluster: ClusterInfo?
}

// The engine returned a complete, correctly framed error response.
struct AnalysisFailure: LocalizedError {
    let errorDescription: String?
}

// I/O is serialized. Cancellation can interrupt a blocked pipe read.
final class Bridge {
    let queue: DispatchQueue
    private let gateStore:URL?
    init(background: Bool = false, gateStore:URL? = nil) {
        self.gateStore = gateStore
        queue = DispatchQueue(label: background ? "org.cytorhytm.training" : "org.cytorhytm.analysis",
                              qos: background ? .utility : .userInitiated)
    }
    private var planes: [(token:String, data:Data)] = []
    private let lock = NSLock()
    private var child: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var scratch: URL?
    private var generation = 0
    private var serial = 0
    private let fm = FileManager.default
    func ticket() -> Int {
        lock.lock(); defer { lock.unlock() }
        return generation
    }
    func cancel() {
        lock.lock()
        generation += 1
        let old = child
        child = nil
        lock.unlock()
        if let old, old.isRunning { old.terminate() }
        queue.async { self.cleanup() }
    }
    // Called by the completed WSP request before the background queue is
    // released. Transfer the verified process, pipes and scratch directory
    // together. The next render still checks source identities and SHA-256.
    func adoptWorkspaceSession(from source: Bridge) {
        precondition(source !== self)
        source.queue.sync {
            source.lock.lock()
            defer { source.lock.unlock() }
            guard let child = source.child, child.isRunning,
                  let input = source.input, let output = source.output, let folder = source.scratch else {return}
            source.child = nil
            source.input = nil; source.output = nil; source.scratch = nil
            source.planes.removeAll()
            cancel()
            let token = ticket()
            queue.sync {
                self.lock.lock()
                defer { self.lock.unlock() }
                guard self.generation == token else {
                    if child.isRunning { child.terminate() }
                    try? self.fm.removeItem(at:folder)
                    return
                }
                self.child = child; self.input = input; self.output = output; self.scratch = folder
            }
        }
    }
    func shutdown() {
        cancel()
        queue.sync {}
    }
    private func cleanup() {
        try? input?.close(); try? output?.close()
        input = nil; output = nil; planes.removeAll()
        if let scratch { try? fm.removeItem(at: scratch) }
        scratch = nil
    }
    private func connect(_ token: Int) throws {
        lock.lock(); defer { lock.unlock() }
        guard token == generation else { throw CancellationError() }
        if child?.isRunning == true { return }
        cleanup()
        let folder = fm.temporaryDirectory.appendingPathComponent("CytoRhytm-\(UUID().uuidString)")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        scratch = folder
        let proc = Process(), inbound = Pipe(), outbound = Pipe()
        proc.executableURL = Bundle.main.resourceURL!.appendingPathComponent("CytoEngine/CytoEngine")
        var arguments = [folder.path]
        if let gateStore {
            do {
                try fm.createDirectory(at:gateStore,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
                arguments.append(gateStore.path)
            } catch { /* Optional cache. Each worker can still evaluate from source. */ }
        }
        proc.arguments = arguments
        proc.currentDirectoryURL = folder
        proc.environment = ["PATH":"/usr/bin:/bin", "HOME":NSHomeDirectory(), "TMPDIR":folder.path,
                            "LC_CTYPE":"UTF-8", "PYTHONNOUSERSITE":"1", "OPENBLAS_NUM_THREADS":"1"]
        proc.standardInput = inbound; proc.standardOutput = outbound
        try proc.run()
        input = inbound.fileHandleForWriting
        output = outbound.fileHandleForReading
        child = proc
    }
    func warmUp() {
        let token = ticket()
        queue.async { try? self.connect(token) }
    }
    private func send(_ command: String, _ doc: Project, _ token: Int, _ draft: Gate? = nil,
                      options: FitOptions? = nil, color: String? = nil, analysis: AnalysisOptions? = nil, adjustment: Adjustment? = nil,
                      sheets: [String]? = nil, separate: Bool? = nil, workspacePath:String? = nil, sampleFolder:String? = nil,
                      selectedOnly: Bool = false,
                      toolInput: ToolInput? = nil,
                      progress: ((AnalysisProgress) -> Void)? = nil) throws -> Data {
        try connect(token)
        serial += 1
        var inputDoc = doc
        inputDoc.clusterRuns = nil; inputDoc.clusterReference = nil; inputDoc.selectedCluster = nil
        inputDoc.selectedEmbedding = nil
        inputDoc.embeddings = nil
        inputDoc.reports = nil; inputDoc.cycleRuns = nil; inputDoc.selectedCycle = nil
        inputDoc.tables = nil
        inputDoc.biologicalIDs = nil
        inputDoc.figures = nil
        inputDoc.layoutPages = nil; inputDoc.selectedLayout = nil
        inputDoc.sampleGroups = nil; inputDoc.sampleGroupColors = nil; inputDoc.wspGroups = nil; inputDoc.wspScales = nil; inputDoc.wspSource = nil; inputDoc.wspReview = nil
        // Layouts and run history live in the document. Send only the active gate definitions.
        if inputDoc.schema >= 4 { inputDoc.schema = 3 }
        let prototype = analysis?.sourceID.flatMap { id in doc.clusterRuns?.first{$0.id == id}?.result.model }
        inputDoc.board = nil
        var payload = try JSONEncoder().encode(Request(serial:serial,command:command,project:inputDoc,
                                                       draft:draft,options:options,color:color,analysis:analysis,adjustment:adjustment,
                                                       sheets:sheets,separate:separate,workspacePath:workspacePath,sampleFolder:sampleFolder,
                                                       prototype:prototype,
                                                       wspProgress:command == "wsp" && progress != nil ? true : nil,
                                                       analysisProgress:command != "wsp" && progress != nil ? true : nil,
                                                       pointTokens:command == "render" ? planes.map { $0.token } : nil,
                                                       selectedOnly:selectedOnly ? true : nil, toolInput:toolInput))
        payload.append(10)
        try input!.write(contentsOf: payload)
        var data = Data()
        // A pipe read can contain several progress lines and part of the final response.
        while true {
            var block = output!.availableData
            if block.isEmpty { throw Failure("本地分析进程已停止，请重试") }
            guard token == ticket() else { throw CancellationError() }
            while let end = block.firstIndex(of:10) {
                data.append(block[..<end])
                block = block[block.index(after:end)...]
                let reply = try JSONDecoder().decode(Response.self, from:data)
                guard reply.protocol == 2, reply.serial == serial else { throw Failure("分析进程版本或任务号不一致") }
                if let message = reply.error { throw AnalysisFailure(errorDescription:message) }
                guard let update = reply.progress else { return data }
                progress?(update)
                data.removeAll(keepingCapacity:true)
            }
            data.append(block)
        }
    }
    func compareGroups(_ input: some Encodable, _ token: Int) throws -> Data {
        try send("groupComparison", Project(), token, toolInput:ToolInput(write:input.encode(to:)))
    }
    func readWorkspace(_ file:URL, folder:URL?, token:Int, progress: ((WSPProgress) -> Void)? = nil) throws -> WSPImport {
        let handler: ((AnalysisProgress) -> Void)? = progress.map { notify in
            { update in
                guard let stage = WSPProgress.Stage(rawValue:update.stage),
                      let current = update.current, let total = update.total else { return }
                notify(WSPProgress(stage:stage, current:current, total:total))
            }
        }
        let data = try send("wsp",Project(),token,workspacePath:file.path,sampleFolder:folder?.path,progress:handler)
        return try JSONDecoder().decode(WSPImport.self,from:data)
    }
    func append(_ doc: Project, _ token: Int) throws -> Sample {
        try JSONDecoder().decode(Sample.self, from:send("append",doc,token))
    }
    struct Appended: Decodable {
        let samples: [Sample]
        let autoLimits: [String:[Double]]
    }
    func extendPanel(_ doc: Project, _ token: Int) throws -> Appended {
        let result = try JSONDecoder().decode(Appended.self,from:send("appendBatch",doc,token))
        let rows = result.samples
        guard rows.count == doc.paths.count - doc.fingerprints.count, rows.allSatisfy({$0.stats.first?.id == "All"})
        else { throw Failure("样本与圈门统计不匹配") }
        return result
    }
    func appendBatch(_ doc: Project, _ token: Int) throws -> [Sample] {
        try extendPanel(doc,token).samples
    }
    func acquisition(_ doc:Project,channel:String,token:Int) throws -> AcquisitionProfile {
        let data = try send("acquisition",doc,token,color:channel)
        var profile = try JSONDecoder().decode(AcquisitionProfile.self,from:data)
        let times = try take("acquisition.f64")
        guard times.count == profile.count*8, profile.trace.count == profile.counts.count,
              profile.counts.reduce(0,+) == profile.count, profile.trace.allSatisfy({$0.isEmpty || $0.count == 3})
        else {throw Failure("Invalid acquisition profile")}
        profile.sorted = times.withUnsafeBytes{Array($0.bindMemory(to:Double.self))}
        return profile
    }
    func matrix(_ doc: Project, _ adjustment: Adjustment, _ token: Int) throws -> MatrixPreview {
        let data = try send("matrix",doc,token,adjustment:adjustment)
        var result = try JSONDecoder().decode(MatrixPreview.self,from:data)
        let points = try take("matrix.f32")
        let n = adjustment.detectors.count, count = result.count
        guard result.axes.count == n, (0...4096).contains(count), result.total >= count,
              points.count == n * count * 8 else { throw Failure("Invalid matrix preview") }
        points.withUnsafeBytes { bytes in
            let numbers = bytes.bindMemory(to:Float.self)
            func column(_ i: Int) -> [Float] { Array(numbers[(i*count)..<((i+1)*count)]) }
            result.before = (0..<n).map(column)
            result.after = (n..<(2*n)).map(column)
        }
        return result
    }
    func render(_ doc: Project, _ token: Int, selectedOnly: Bool = false) throws -> Frame {
        var frame = try JSONDecoder().decode(Frame.self, from: send("render", doc, token, selectedOnly:selectedOnly))
        let url = scratch!.appendingPathComponent("points.f32")
        defer { try? fm.removeItem(at: url) }
        if let key = frame.pointToken, let i = planes.firstIndex(where: { $0.token == key }) {
            frame.points = planes.remove(at:i).data
        } else {
            // The path is unlinked below. Existing mappings stay immutable.
            frame.points = try Data(contentsOf:url, options:frame.pointCount > 0 ? .alwaysMapped : [])
        }
        guard frame.samples.count == doc.paths.count, frame.axes.count == 2,
              frame.samples.indices.contains(doc.selected), frame.samples[doc.selected].pending != true,
              frame.histogram.count == 256, frame.histogram.reduce(0,+) == frame.visibleCount(histogram:true),
              (0...frame.count).contains(frame.outsideCount(histogram:false)),
              frame.pointCount == frame.count, frame.points.count == 8 * frame.pointCount
        else { throw Failure("坐标或事件数不匹配") }
        if let key = frame.pointToken {
            planes.append((key,frame.points))
            while planes.count > 6 || planes.reduce(0, { $0 + $1.data.count }) > 96 * 1024 * 1024 {
                planes.removeFirst()
            }
        }
        return frame
    }
    func summaries(_ doc: Project, _ token: Int, progress: ((AnalysisProgress) -> Void)? = nil) throws -> [Sample] {
        struct Result: Decodable { let samples: [Sample] }
        let rows = try JSONDecoder().decode(Result.self,from:send("summaries",doc,token,progress:progress)).samples
        guard rows.map(\.sha) == doc.fingerprints,
              rows.allSatisfy({ $0.pending != true && $0.stats.first?.id == "All" })
        else { throw Failure("样本与圈门统计不匹配") }
        return rows
    }
    func gateSummaries(_ snapshot: Project, indices: [Int], token: Int) throws -> [Sample] {
        struct Result: Decodable { let samples: [Sample] }
        let data = try send("gateSummaries",snapshot,token,toolInput:ToolInput(write:indices.encode(to:)))
        let rows = try JSONDecoder().decode(Result.self,from:data).samples
        guard rows.map(\.sha) == indices.map({ snapshot.fingerprints[$0] }),
              rows.allSatisfy({ $0.pending != true && $0.stats.first?.id == "All" })
        else { throw Failure("样本与圈门统计不匹配") }
        return rows
    }
    func preview(_ doc: Project, _ gate: Gate, _ token: Int) throws -> [Int] {
        let data = try send("preview", doc, token, gate, selectedOnly:true)
        guard let counts = try JSONDecoder().decode(Response.self, from: data).counts,
              counts.count == (gate.kind == "quadrant" ? 4 : 1) else { throw Failure("未收到圈门统计") }
        return counts
    }
    private func take(_ name: String) throws -> Data {
        let url = scratch!.appendingPathComponent(name)
        defer { try? fm.removeItem(at:url) }
        return try Data(contentsOf:url)
    }
    func fit(_ doc: Project, _ opts: FitOptions, _ token: Int,
             progress: ((AnalysisProgress) -> Void)? = nil) throws -> Embedding {
        let reply = try send("umap",doc,token,options:opts,progress:progress)
        progress?(AnalysisProgress(stage:"finish"))
        let details = try JSONDecoder().decode(FitDetails.self,from:reply)
        let run = try Embedding(id:UUID(),options:opts,details:details,
            fingerprints:opts.indices.map{doc.fingerprints[$0]},gates:doc.gates,
            xy:take("umap.f32"),keys:take("keys.u32"),tubeGates:doc.tubeGates,exclusions:doc.exclusions,residual:doc.residual,tubeModes:doc.tubeModes)
        try run.validate(doc)
        return run
    }
    func linkRows(_ doc:Project,_ keys:Data,_ color:String,_ token:Int) throws -> Data {
        try link(doc,keys,color,token).points
    }
    func link(_ doc: Project, _ keys: Data, _ color: String, _ token: Int) throws -> LinkedRows {
        struct Reply: Decodable { let colorScale: MapColorScale? }
        try connect(token)
        let url = scratch!.appendingPathComponent("keys.u32")
        defer { try? fm.removeItem(at:url) }
        try keys.write(to:url,options:.atomic)
        let reply = try send("link",doc,token,color:color)
        let scale = try JSONDecoder().decode(Reply.self,from:reply).colorScale
        if let scale {
            guard scale.channel == color, [1,5].contains(scale.values.count), (0...0.5).contains(scale.inset)
            else { throw Failure("Invalid channel color scale") }
        }
        let data = try take("linked.f32")
        guard data.count == 2*keys.count else { throw Failure("Invalid linked rows") }
        return LinkedRows(points:data,colorScale:scale)
    }
    func markerSummary(_ doc:Project, run:ClusterRun, token:Int) throws -> (medians:[[Double]],percentiles:[[Double]]) {
        struct Reply:Decodable {let markerMedians:[[Double]], heat:[[Double]]?}
        if let medians = run.result.markerMedians, let heat = run.result.heat {return (medians,heat)}
        guard let labels = run.result.assignments else {throw Failure("Missing cluster data")}
        try connect(token)
        let url = scratch!.appendingPathComponent("assignments.u32")
        defer {try? fm.removeItem(at:url)}
        try labels.write(to:url,options:.atomic)
        var source = doc
        source.residual = run.residual
        source.tubeModes = run.tubeModes
        let command = run.result.heat == nil ? "markerHeatmap" : "markerMedians"
        let data = try send(command,source,token,analysis:run.options)
        let reply = try JSONDecoder().decode(Reply.self,from:data)
        let medians = run.result.markerMedians ?? reply.markerMedians
        try run.result.validateMedians(medians,run.options)
        guard let heat = run.result.heat ?? reply.heat, heat.count == medians.count,
              heat.indices.allSatisfy({ i in
                  heat[i].count == medians[i].count && heat[i].allSatisfy{(0...1).contains($0)}
              }) else {throw Failure("Invalid event percentiles")}
        return (medians,heat)
    }
    func tool<Input: Encodable, Output: Decodable>(_ panel: Panel, _ input: Input, labels: Data?,
                                                   project: Project, token: Int) throws -> Output {
        guard panel.isTool else { throw Failure("Unknown analysis") }
        try connect(token)
        let file = scratch!.appendingPathComponent("tool-labels.bin")
        defer { if labels != nil { try? fm.removeItem(at:file) } }
        if let labels { try labels.write(to:file,options:.atomic) }
        let data = try send(panel.rawValue,project,token,toolInput:ToolInput(write:input.encode(to:)))
        return try JSONDecoder().decode(ToolOutput<Output>.self, from:data).result
    }
    private struct ToolOutput<Value: Decodable>: Decodable { let result: Value }

    func analyze(_ doc: Project, _ settings: AnalysisOptions, _ token: Int,
                 progress: ((AnalysisProgress) -> Void)? = nil) throws -> Report {
        var settings = settings
        if settings.isSOM && settings.metaMode == nil { settings.metaMode = .standard }
        let data = try send("report",doc,token,analysis:settings,progress:progress)
        progress?(AnalysisProgress(stage:"finish"))
        var result = try JSONDecoder().decode(AnalysisResult.self,from:data)
        if settings.kind == .statistics {
            result.independentSamples = settings.indices.filter { doc.strategy($0) != nil }
        }
        if settings.kind == .clusters { result.assignments = try take("clusters.u32") }
        if settings.isSOM {
            result.nodes = try take("nodes.u16")
            result.distances = try take("distance.f32")
        }
        try result.validate(settings,doc)
        return Report(options:settings,result:result)
    }
    func excel(_ doc: Project, sheets: [String], separate: Bool, to target: URL, _ token: Int,
               csv: (Int) throws -> Data) throws {
        try connect(token)
        let folder = scratch!.appendingPathComponent("excel")
        let files = sheets.indices.map { scratch!.appendingPathComponent("table-\($0).csv") }
        defer {
            for file in files { try? fm.removeItem(at:file) }
            try? fm.removeItem(at:folder)
        }
        for i in sheets.indices {
            guard token == ticket() else { throw CancellationError() }
            try csv(i).write(to:files[i],options:.atomic)
        }
        _ = try send("excel",doc,token,sheets:sheets,separate:separate)
        guard token == ticket() else { throw CancellationError() }
        if separate { try fm.moveItem(at:folder,to:target) }
        else { try Data(contentsOf:folder.appendingPathComponent("Statistics.xlsx")).write(to:target,options:.atomic) }
    }
    func export(_ doc: Project, to target: URL, _ token: Int) throws {
        guard !fm.fileExists(atPath: target.path) else { throw Failure("请选择一个新的导出文件夹名称") }
        try connect(token)
        let folder = scratch!.appendingPathComponent("export")
        defer { try? fm.removeItem(at: folder) }
        _ = try send("export", doc, token)
        guard token == ticket() else { throw CancellationError() }
        try fm.moveItem(at: folder, to: target)
    }

    func handoff(_ doc: Project, to target: URL, _ token: Int) throws {
        guard !fm.fileExists(atPath:target.path) else { throw CocoaError(.fileWriteFileExists) }
        guard !doc.paths.isEmpty, doc.paths.count == doc.fingerprints.count else {
            throw Failure("Sample fingerprints are incomplete")
        }
        try connect(token)
        let root = scratch!
        let folder = root.appendingPathComponent("handoff")
        let metadata = root.appendingPathComponent("handoff.json")
        let keys = root.appendingPathComponent("handoff-keys.u32")
        let xy = root.appendingPathComponent("handoff-xy.f32")
        let labels = root.appendingPathComponent("handoff-labels.u32")
        defer {
            for url in [folder,metadata,keys,xy,labels] { try? fm.removeItem(at:url) }
        }
        let selected = HandoffSelection(doc)
        var info = HandoffMetadata(groups:doc.groupNames,
                                   biologicalIDs:doc.fingerprints.map { doc.biologicalIDs?[$0] ?? "" },
                                   omitted:selected.omitted)
        if let map = selected.umap {
            try map.validate(doc)
            guard token == ticket() else { throw CancellationError() }
            info.umap = .init(id:map.id,options:map.options,details:map.details,fingerprints:map.fingerprints)
            try map.keys.write(to:keys)
            try map.xy.write(to:xy)
        }
        if let run = selected.cluster {
            try run.result.validate(run.options,doc)
            guard token == ticket() else { throw CancellationError() }
            guard let assignments = run.result.assignments else { throw Failure("Missing cluster labels") }
            info.cluster = .init(id:run.id,name:run.name,options:run.options,fingerprints:run.fingerprints)
            try assignments.write(to:labels)
        }
        try JSONEncoder().encode(info).write(to:metadata)
        _ = try send("handoff",doc,token)
        guard token == ticket() else { throw CancellationError() }

        // A cross-volume move can be a copy. Stage beside the destination so
        // only the final exclusive rename makes a completed package visible.
        let stage = target.deletingLastPathComponent().appendingPathComponent(".cytorhytm-" + UUID().uuidString)
        try fm.createDirectory(at:stage,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer { try? fm.removeItem(at:stage) }
        let staged = stage.appendingPathComponent("handoff")
        try fm.moveItem(at:folder,to:staged)
        lock.lock()
        defer { lock.unlock() }
        guard token == generation else { throw CancellationError() }
        guard renamex_np(staged.path,target.path,UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)
        }
    }
}
