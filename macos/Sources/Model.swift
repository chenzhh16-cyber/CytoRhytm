import Foundation

struct Failure: LocalizedError {
    let message: String
    init(_ text: String) { message = text }
    var errorDescription: String? { message }
}

struct AcquisitionFilter:Codable,Equatable {
    let channel:String?
    var intervals:[[Double]]
    var valid:Bool {intervals.allSatisfy{$0.count == 2 && $0[0] <= $0[1]}}
}

struct AcquisitionProfile:Decodable {
    let channel:String?,unit:String,count:Int,low:Double,high:Double
    let counts:[Int],trace:[[Double]],reversed:Bool
    var sorted = [Double]()
    enum CodingKeys:String,CodingKey {case channel,unit,count,low,high,counts,trace,reversed}
    // Half-open index range for a closed interval of times, including duplicate ticks.
    func hits(_ interval:[Double]) -> Int {
        func bound(_ x:Double,upper:Bool)->Int {
            var lo = 0,hi = sorted.count
            while lo < hi {
                let mid = (lo+hi)/2
                if sorted[mid] < x || (upper && sorted[mid] == x) {lo = mid+1}
                else {hi = mid}
            }
            return lo
        }
        return bound(interval[1],upper:true)-bound(interval[0],upper:false)
    }
}

struct WSPGrid: Codable, Equatable {
    let resolution: Int
    let linear: [String:[Double]]
}

struct WSPTimeAxis: Codable, Equatable {
    let gain: Double
    let minimum, maximum: Double?
}

struct Gate: Codable, Equatable, Identifiable {
    var id, parent, kind, x, y: String
    var bounds: [Double]?
    var vertices: [[Double]]?
    var region: String?
    var cuts: [Double]?
    var xScale, yScale: String?
    var quadrantGroup: UUID?
    var members: [String:Data]?
    var origin: String?
    var embeddingID: UUID?
    var wspGrid: WSPGrid?
    var wspTimeEdge: Bool?

    mutating func freezeAxes(_ scales: [String:String]) {
        if xScale == nil { xScale = scales[x] ?? "linear" }
        if yScale == nil { yScale = scales[y] ?? "linear" }
    }
}

struct FitOptions: Codable, Equatable {
    let indices: [Int], features: [String], limit: Int, parent: String
    var perTube, neighbors, epochs, seed: Int?
    var minDist: Double?
    var transform: String?
    var standardize: Bool?
    var tubeLimits: [Int]?
    static let defaultLearningRate = 1.0
    var spread: Double?
    var learningRate: Double? = FitOptions.defaultLearningRate
    // Projects saved before this field existed used the original MLX rate.
    var effectiveLearningRate: Double { learningRate ?? 1.0 }
    var negativeSampleRate: Int?
}
struct FitDetails: Codable, Equatable {
    let count, available, epochs, neighbors, seed: Int
    let seconds, minDist: Double
    let preprocessing: String
    // Results created before the Adam migration have no backend field.
    static let adamBackend = "umap-learn-0.6.1-adam-v1"
    var backend: String?
    var nJobs: Int?
    var optimizer, `init`, metric: String?
    var compatibilityLayout: Bool?
    var usesAdam: Bool { backend == Self.adamBackend }
    var backendLabel: String {
        usesAdam ? "umap-learn · Adam" : (backend ?? "MLX · Metal")
    }
    var methodSummary: String {
        [backend ?? "MLX · Metal", self.`init`, metric, nJobs.map { "n_jobs \($0)" }]
            .compactMap { $0 }.joined(separator:" · ")
    }
}
struct Embedding: Codable, Identifiable, Equatable {
    var id: UUID
    let options: FitOptions
    let details: FitDetails
    let fingerprints: [String]
    let gates: [Gate]
    // Two little-endian Float32 coordinates and two UInt32 source keys per point.
    let xy, keys: Data
    var selection: Data?
    var tubeGates: [String:TubeStrategy]?
    var exclusions:[String:AcquisitionFilter]?
    var residual: Adjustment?
    var tubeModes: [String:String]?
    private var validSampleSize:Bool {
        if let quotas = options.tubeLimits {
            return (options.perTube ?? 0) == 0 && quotas.count == options.indices.count && quotas.allSatisfy{(0...Int(Int32.max)).contains($0)}
                && details.count <= quotas.reduce(0,+)
        }
        if let cap = options.perTube, cap > 0 {
            return cap <= Int(Int32.max) && details.count <= cap*options.indices.count
        }
        return details.count == (options.limit == 0 ? details.available : min(options.limit,details.available))
    }
    func current(_ doc:Project) -> Bool {
        guard residual == doc.residual, fingerprints.allSatisfy({
            exclusions?[$0] == doc.exclusions?[$0] && tubeModes?[$0] == doc.tubeModes?[$0]
        }) else {return false}
        guard options.parent != "All" else {return true}
        var original = doc
        original.gates = gates; original.tubeGates = tubeGates
        return options.indices.allSatisfy { i in
            original.ancestry(options.parent,i) == doc.ancestry(options.parent,i) &&
            doc.hasPopulation(options.parent,in:i)
        }
    }
    // Resolve saved gate highlights in the same coordinate system as the fit.
    // A newly drawn gate can still be chosen explicitly as a live overlay.
    func source(_ doc:Project, highlight:String?) -> Project {
        var source = doc
        source.residual = residual
        source.tubeModes = tubeModes
        source.gates = gates
        source.tubeGates = tubeGates
        source.exclusions = exclusions
        if let highlight, !options.indices.allSatisfy({source.hasPopulation(highlight,in:$0)}) {
            source.gates = doc.gates
            source.tubeGates = doc.tubeGates
        }
        return source
    }
    func validate(_ doc: Project) throws {
        let indices = options.indices
        guard !indices.isEmpty, indices == Array(Set(indices)).sorted(),
              indices.allSatisfy(doc.paths.indices.contains),
              fingerprints == indices.map({ doc.fingerprints[$0] }),
              details.count > 0, details.available >= details.count, options.limit >= 0,
              validSampleSize,
              xy.count % 8 == 0, xy.count/8 == details.count, keys.count == xy.count,
              selection == nil || (selection?.count == details.count && selection!.allSatisfy({$0 < 2})),
              xy.withUnsafeBytes({ $0.bindMemory(to:Float.self).allSatisfy({$0.isFinite}) })
        else { throw Failure("Invalid UMAP data") }
        let allowed = Dictionary(uniqueKeysWithValues:indices.enumerated().map{ (UInt32($0.element), $0.offset) })
        try keys.withUnsafeBytes { raw in
            let ids = raw.bindMemory(to:UInt32.self)
            var count = 0
            for j in stride(from:0,to:ids.count,by:2) {
                guard let slot = allowed[ids[j]], j == 0 || ids[j] > ids[j-2] ||
                        (ids[j] == ids[j-2] && ids[j+1] > ids[j-1]) else { throw Failure("Invalid UMAP row") }
                count = j == 0 || ids[j] != ids[j-2] ? 1 : count+1
                let limit = options.tubeLimits?[slot] ?? ((options.perTube ?? 0) > 0 ? options.perTube! : Int.max)
                guard count <= limit else {throw Failure("Invalid UMAP tube count")}
            }
        }
    }
}

enum Panel: String, Codable, CaseIterable {
    case board, gating, compensation, umap, clusters, statistics, cycle, layout
    case assay, proliferation, differential, quality

    var isTool: Bool {
        switch self {
        case .assay, .proliferation, .differential, .quality: return true
        default: return false
        }
    }
    var isAnalysis: Bool {
        isTool || [.compensation, .umap, .clusters, .cycle].contains(self)
    }
    var shortcut: String {
        switch self {
        case .board: return "1"
        case .gating: return "2"
        case .compensation: return "3"
        case .umap: return "4"
        case .clusters: return "5"
        case .statistics: return "6"
        case .cycle: return "7"
        case .layout: return "8"
        case .assay: return "a"
        case .proliferation: return "p"
        case .differential: return "d"
        case .quality: return "k"
        }
    }
}
enum SOMMode: String, Codable { case standard, fast }

struct AnalysisOptions: Codable, Equatable {
    let kind: Panel, indices: [Int], features: [String], parent: String
    var k: Int = 6
    var confirmed = false
    var center: Double?
    var percentile: Double?
    var allGates: Bool?
    var populations, methods: [String]?
    var reference: String?
    var additionalReferences: [String]?
    var references: [String] { reference.map { [$0] + (additionalReferences ?? []) } ?? [] }
    var algorithm: String?
    var side, epochs, limit, perTube, seed: Int?
    var transform: String?
    var standardize, stability: Bool?
    var markers: [String]?
    var sourceID: UUID?
    var mergedGroups: [Int]?
    var tubeLimits: [Int]?
    var metaMode: SOMMode?
    var isSOM: Bool { algorithm == "flowsom" }
    var method: String { isSOM ? "FlowSOM" : "K-means" }
    func group(_ j:Int) -> String { (isSOM ? "M" : "C") + String(j+1) }
}
struct SOMModel: Codable, Equatable {
    let side, training: Int
    let features: [String], codes: [[Double]], offset, scale: [Double]
    let transform: String, standardize: Bool
}
struct HeatmapSettings:Codable,Equatable {
    enum Scale:String,Codable,CaseIterable {
        case relative = "asinh"
        case percentile, background
    }
    var scale:Scale = .relative
    // Thresholds use signed, linear channel units. Detector names are stable
    // across tube column permutations and distinguish repeated marker labels.
    var thresholds = [String:Double]()
    func valid(for options:AnalysisOptions) -> Bool {
        let markers = Set(options.markers ?? options.features)
        return thresholds.allSatisfy{markers.contains($0.key) && $0.value.isFinite}
    }
}
struct ClusterRun: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    let report: Report
    let fingerprints: [String]
    let parents: [[Gate]]
    let residual: Adjustment?
    let tubeModes: [String:String]?
    var exclusions:[String:AcquisitionFilter]?
    var heatmapSettings:HeatmapSettings?
    var groupAnnotations:[Int:String]?
    func displayGroup(_ index:Int) -> String {
        let code = options.group(index)
        guard options.isSOM, let label = groupAnnotations?[index]?.trimmingCharacters(in:.whitespacesAndNewlines), !label.isEmpty else {return code}
        return code + " · " + label
    }
    mutating func annotate(_ index:Int, _ label:String) -> Bool {
        let text = label.trimmingCharacters(in:.whitespacesAndNewlines)
        guard options.isSOM, (0..<options.k).contains(index), text.rangeOfCharacter(from:.controlCharacters) == nil else {return false}
        var values = groupAnnotations ?? [:]
        values[index] = text.isEmpty ? nil : text
        groupAnnotations = values.isEmpty ? nil : values
        return true
    }
    var heatmap:HeatmapSettings {heatmapSettings ?? HeatmapSettings()}
    var options: AnalysisOptions {
        // Stored runs predating consensus always used the fast trainer.
        var saved = report.options
        if saved.isSOM && saved.metaMode == nil { saved.metaMode = .fast }
        return saved
    }
    var result: AnalysisResult { report.result }
    init(_ report: Report, _ doc: Project, name: String) {
        self.report = report; self.name = name
        let opts = report.options
        fingerprints = opts.indices.map {doc.fingerprints[$0]}
        parents = opts.indices.map {doc.ancestry(opts.parent, $0)}
        residual = doc.residual; exclusions = doc.exclusions; tubeModes = doc.tubeModes
    }
    func current(_ doc:Project) -> Bool {
        residual == doc.residual && fingerprints.allSatisfy({
            exclusions?[$0] == doc.exclusions?[$0] && tubeModes?[$0] == doc.tubeModes?[$0]
        }) && options.indices.enumerated().allSatisfy { j,i in
            doc.fingerprints.indices.contains(i) && doc.fingerprints[i] == fingerprints[j] &&
            doc.ancestry(options.parent,i) == parents[j] &&
            (options.parent == "All" || parents[j].first?.id == options.parent)
        }
    }
}
struct ClusterReference: Codable, Equatable {
    let run: UUID
    let groups: Set<Int>
}
struct StatAxis: Codable, Equatable {
    let scale: String
    let bounds: [Double]
    let bins: Int
}
struct GateComparison: Codable, Equatable {
    let refMissing: Bool?
    let intersection, refCount: Int?
    let pctReference, pctTarget: Double?
}
struct SummaryRow: Codable, Equatable {
    let index, count: Int
    let means, medians: [Double]?
    var sizes: [Int]?
    let gate, parentGate, grandGate: String?
    let missing, refMissing: Bool?
    let intersection, refCount: Int?
    let pctReference, pctTarget: Double?
    let pctParent, pctGrand, pctTotal: Double?
    let metrics: [[String:Double?]]?
    let comparisons: [GateComparison]?
    func comparison(_ i:Int) -> GateComparison {
        if i > 0, let comparisons, comparisons.indices.contains(i-1) { return comparisons[i-1] }
        return GateComparison(refMissing:refMissing,intersection:intersection,refCount:refCount,
                              pctReference:pctReference,pctTarget:pctTarget)
    }
}
struct DNAFit: Codable, Equatable {
    let index, total: Int
    let valid: Bool
    let included: Int?
    let low, high, residual: Double?
    let bins: [Int]?
    let fit, fractions, peaks: [Double]?
}
struct AnalysisResult: Codable, Equatable {
    var rows: [SummaryRow]
    let cycles: [DNAFit]
    var profiles: [[Double]]
    var assignments: Data?
    var statAxes: [StatAxis]?
    var training: Int?
    // Freeze the strategy column for saved statistics, even after a local gate edit.
    var independentSamples: [Int]?
    // Saved statistics and DNA fits retain their original detector labels.
    var compensatedChannels: [Int:[String]]?
    var backend: String?
    var model: SOMModel?
    var heat: [[Double]]?
    var markerMedians: [[Double]]?
    var nodeGroups, nodeCounts: [Int]?
    var edges: [[Int]]?
    var nodes, distances: Data?
    var agreement: [Double]?
    func validateMedians(_ matrix:[[Double]], _ o:AnalysisOptions) throws {
        let width = (o.markers ?? o.features).count
        guard matrix.count == o.k, matrix.indices.allSatisfy({ j in
            let empty = rows.allSatisfy{ $0.sizes?[j] == 0 }
            return matrix[j].count == (empty ? 0 : width) && matrix[j].allSatisfy(\.isFinite)
        }) else {throw Failure("Invalid marker medians")}
    }
    func validate(_ o: AnalysisOptions, _ doc: Project) throws {
        let n = o.features.count
        let error = Failure("Invalid analysis result")
        guard !o.indices.isEmpty, o.indices.allSatisfy(doc.paths.indices.contains),
              (n > 0 || o.kind == .statistics), o.features.allSatisfy({doc.scales[$0] != nil}),
              [.clusters,.statistics,.cycle].contains(o.kind),
              (o.kind == .statistics && (o.allGates == true || o.populations != nil)
                ? Set(rows.map(\.index)) == Set(o.indices)
                : (o.kind == .cycle ? cycles.map(\.index) : rows.map(\.index)) == o.indices)
        else { throw error }
        if o.kind == .clusters {
            let maximum = o.isSOM ? 64 : 32
            if let merged = o.mergedGroups {
                guard o.sourceID != nil, (1...maximum).contains(o.k), merged.count >= 2,
                      merged.count <= maximum - o.k + 1, merged == Set(merged).sorted(),
                      merged.allSatisfy({ (0..<(o.k + merged.count - 1)).contains($0) }) else {throw error}
            }
            guard ((o.mergedGroups == nil ? 2 : 1)...maximum).contains(o.k), profiles.count == o.k,
                  o.indices == Set(o.indices).sorted(), Set(o.features).count == n,
                  profiles.allSatisfy({$0.count == n}), let assignments, assignments.count % 12 == 0,
                  rows.allSatisfy({ $0.sizes?.count == o.k && $0.count >= 0 && $0.count <= assignments.count/12 }),
                  rows.map(\.count).reduce(0,+) == assignments.count/12 else {throw error}
            try assignments.withUnsafeBytes { raw in
                let ids = raw.bindMemory(to:UInt32.self)
                var pos = 0
                for row in rows {
                    var counts = [Int](repeating:0,count:o.k)
                    for j in 0..<row.count {
                        guard Int(ids[pos]) == row.index, Int(ids[pos+2]) < o.k,
                              j == 0 || ids[pos+1] > ids[pos-2] else { throw error }
                        counts[Int(ids[pos+2])] += 1
                        pos += 3
                    }
                    if counts != row.sizes { throw error }
                }
            }
            let markers = o.markers ?? o.features
            guard Set(markers).count == markers.count, Set(o.features).isSubset(of:markers),
                  markers.allSatisfy({doc.scales[$0] != nil}) else {throw error}
            if let heat {
                guard heat.count == o.k, heat.allSatisfy({ row in
                    row.isEmpty || (row.count == markers.count && row.allSatisfy{ (0...1).contains($0) })
                }) else {throw error}
            }
            if let markerMedians {try validateMedians(markerMedians,o)}
            if o.isSOM {
                let count = assignments.count/12
                guard let model, let nodes, let distances, let nodeGroups, let nodeCounts, let edges,
                      (2...20).contains(model.side), o.side == model.side,
                      model.features == o.features, model.codes.count == model.side * model.side,
                      model.codes.allSatisfy({$0.count == n}), model.scale.count == n,
                      model.scale.allSatisfy({$0>0}), model.offset.count == n,
                      nodes.count == count*2, distances.count == count*4,
                      distances.withUnsafeBytes({$0.bindMemory(to:Float.self).allSatisfy{$0.isFinite && $0>=0}}),
                      nodeGroups.count == model.codes.count, nodeCounts.count == nodeGroups.count,
                      nodeGroups.allSatisfy({(0..<o.k).contains($0)}), edges.count == nodeGroups.count-1,
                      edges.allSatisfy({$0.count==2 && $0.allSatisfy(nodeGroups.indices.contains)})
                else { throw error }
                var totals = Array(repeating:0,count:nodeGroups.count)
                try nodes.withUnsafeBytes { raw in
                    try assignments.withUnsafeBytes { labels in
                        let a = labels.bindMemory(to:UInt32.self)
                        for (i,node) in raw.bindMemory(to:UInt16.self).enumerated() {
                            let j = Int(node)
                            guard totals.indices.contains(j), nodeGroups[j] == Int(a[3*i+2]) else {throw error}
                            totals[j] += 1
                        }
                    }
                }
                guard totals == nodeCounts else { throw error }
            }
        } else if o.kind == .statistics {
            guard Set(o.references).count == o.references.count,
                  (o.additionalReferences == nil || o.reference != nil),
                  rows.allSatisfy({ ($0.comparisons?.count ?? 0) == (o.additionalReferences?.count ?? 0) })
            else {throw error}
            if let statAxes, statAxes.count != n || statAxes.contains(where:{$0.bounds.count != 2}) {throw error}
            for row in rows {
                let size = row.count == 0 ? 0 : n
                guard row.count >= 0, row.means?.count == size, row.medians?.count == size, row.metrics == nil || row.metrics?.count == size else { throw error }
            }
        } else {
            for fit in cycles where fit.valid {
                guard fit.bins?.count == 180, fit.fit?.count == 180, fit.peaks?.count == 2,
                      fit.fractions?.count == 3, fit.included != nil, fit.residual != nil else { throw error }
            }
        }
    }
}
struct Report: Codable, Equatable {
    let options: AnalysisOptions, result: AnalysisResult
}

struct GroupComparisonSettings: Codable, Equatable {
    var gate, method, channel: String?
    var reference: Int?
    var excluded = Set<String>()
    var paired = false
    var rank = false
    var plot = "sd"
}

struct StatTable: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var options: AnalysisOptions
    var result: AnalysisResult?
    var waiting: Bool?
    var comparison: GroupComparisonSettings?
    var report: Report? { result.map{Report(options:options,result:$0)} }
}

struct Adjustment: Codable, Equatable {
    let detectors: [String]
    var matrix: [[Double]]
    init(_ names: [String]) {
        detectors = names
        matrix = names.indices.map { i in names.indices.map { i == $0 ? 1.0 : 0.0 } }
    }
    var identity: Bool { self == Adjustment(detectors) }
}

struct MatrixPreview: Decodable {
    let axes: [Domain]
    let total, count: Int
    var before = [[Float]](), after = [[Float]]()
    enum CodingKeys: String, CodingKey { case axes, total, count }
}

struct TubeStrategy: Codable, Equatable {
    var gates: [Gate]
    var histogramIDs: Set<String>?
}
enum HistogramMode:String,Codable,CaseIterable { case count, modal, percent }

struct PlotLayer:Codable,Hashable,Identifiable {
    var id = UUID()
    var sha, gate:String
    var color:UInt32
    var opacity = 0.80
}
struct OverlayStyle:Codable,Hashable {
    var layers:[PlotLayer]
    var fill = true
}
enum MapExtent:String, Codable, CaseIterable {
    case automatic, full, central998, central98, central95
}
struct MapFilter: Codable, Hashable {
    static let byCluster = "\u{0}cluster"
    static let byGroup = "\u{0}group"
    var x, y: String
    enum Emphasis: Codable, Hashable {
        case samples(Set<Int>)
        case groups(Set<String>)
        case clusters(Set<Int>)
        // Index of a tick on the transformed color scale, not a percentile.
        case intensity(Int)
    }
    var color = "" {
        didSet { if color != oldValue { emphasis = nil } }
    }
    var emphasis: Emphasis?
    var tube: Int?
    // nil means all groups. An empty name selects only unassigned tubes.
    var group: String?
    var channel:String { color == Self.byGroup || color == Self.byCluster ? "" : color }
    func includes(_ tubeIndex:Int, names:[String]) -> Bool {
        if let tube, tubeIndex != tube {return false}
        guard let group else {return true}
        return names.indices.contains(tubeIndex) && names[tubeIndex] == group
    }
    var gate: String?
    var zoomed = false
    // Preserve full and 99.8% framing in existing saved figures.
    var framing: MapExtent?
    var extent: MapExtent {
        get { zoomed ? framing ?? .central998 : .full }
        set { zoomed = newValue != .full; framing = zoomed ? newValue : nil }
    }
}

// The detector pair remains available when switching back from a projection.
struct GateAxes:Codable,Equatable {
    let gate:String
    let embedding:UUID?
}

struct MapSource:Codable,Hashable {
    var gateOnly:Bool?
    let run:UUID
    var filter:MapFilter
    var hasNamedGroups:Bool?
    let cluster:UUID?
    // nil for UMAP, non-nil for the matched-event view in Population Results.
    let groups:Set<Int>?
    var legendSlots:Int
    var gradient:Bool {!filter.channel.isEmpty}
    func exists(in doc:Project) -> Bool {
        guard let embedding = doc.embeddings?.first(where:{$0.id == run}) else {return false}
        if gateOnly == true {
            guard let tube = filter.tube,let gate = filter.gate,embedding.options.indices.contains(tube),
                  doc.hasPopulation(gate,in:tube) else {return false}
            return embedding.options.indices.allSatisfy{doc.hasPopulation(embedding.options.parent,in:$0)}
        }
        if let group = filter.group {
            let names = doc.groupNames
            guard embedding.options.indices.contains(where:{names[$0] == group}) else {return false}
        }
        if let gate = filter.gate {
            let source = embedding.source(doc,highlight:gate)
            guard embedding.options.indices.allSatisfy({source.hasPopulation(gate,in:$0)}) else {return false}
        }
        if let cluster, doc.clusterRuns?.contains(where:{$0.id == cluster}) != true {return false}
        return true
    }
}
struct FigurePosition:Codable,Equatable {
    var x, y:Double
    var scale = 1.0
    static let maximum = 1_000_000.0
    var valid:Bool { (0...Self.maximum).contains(x) && (0...Self.maximum).contains(y) && (0.35...3).contains(scale) }
}

struct FigureStyle: Codable, Hashable {
    var titleSize: Double?
    var subtitleSize: Double?
    var axisTitleSize: Double?
    var tickSize: Double?
    var gateLabelSize: Double?
    var legendSize: Double?
    var showTitle: Bool?
    var showSubtitle: Bool?
    var customTitle: String?
    var customXLabel: String?
    var customYLabel: String?
    var showTicks: Bool?
    var showGrid: Bool?
    var showGates: Bool?
    var gateLineWidth: Double?
    var gateColor: UInt32?
    var showGateName: Bool?
    var showGatePercent: Bool?
    var showGateCount: Bool?
    var gateLabelOpaque: Bool?
    var showBorder: Bool?
    var showLegend: Bool?

    var isDefault: Bool { self == FigureStyle() }
}

// A figure keeps its original axes but always resolves the tube's current gates.
struct Figure: Codable, Hashable, Identifiable {
    var id = UUID()
    let sha, gate, x, y: String
    var xScale, yScale: String
    var xLimits, yLimits: [Double]?
    var histogram, density, full: Bool
    var dots: Double
    var fitGate: Bool?
    var mode:HistogramMode?
    var overlay:OverlayStyle?
    var map:MapSource?
    var style:FigureStyle?
    init(_ doc: Project, _ i: Int) {
        // A lazy thumbnail can be released after the previous project has closed.
        sha = doc.fingerprints.indices.contains(i) ? doc.fingerprints[i] : ""
        mode = doc.isHistogram ? doc.histogramMode : nil
        gate = doc.focus
        x = doc.x; y = doc.y
        xScale = doc.scales[x] ?? "linear"; yScale = doc.scales[y] ?? "linear"
        xLimits = doc.ranges?[x]; yLimits = doc.ranges?[y]
        fitGate = doc.fitGate
        histogram = doc.isHistogram; density = doc.density; full = doc.fullRange == true; dots = doc.dotSize
    }
    // Two plot views can show the same data on different layout pages.
    var viewKey: Figure {
        var copy = self
        copy.id = LayoutPage.firstID
        copy.style = nil
        return copy
    }
    func source(_ doc: Project) -> Project? {
        guard map == nil, let i = doc.fingerprints.firstIndex(of:sha) else {return nil}
        var d = doc
        d.selected = i
        guard d.hasPopulation(gate) else {return nil}
        d.focus = gate; d.x = x; d.y = y
        d.scales[x] = xScale; d.scales[y] = yScale
        var ranges = d.ranges ?? [:]
        ranges[x] = xLimits; ranges[y] = yLimits
        d.ranges = ranges.isEmpty ? nil : ranges
        if histogram { d.histogramMode = mode }
        d.isHistogram = histogram; d.density = density; d.fullRange = full ? true : nil
        d.fitGate = fitGate
        d.pointSize = dots == 1 ? nil : dots
        return d
    }
}
struct LayoutPage: Codable, Identifiable, Equatable {
    static let firstID = UUID(uuidString:"00000000-0000-0000-0000-000000000001")!
    var id = UUID()
    var name: String
    var figures: [Figure] = []
    var columns = 2
    var horizontalGap, verticalGap:Double?
    var textScale:Double?
    var freeform:Bool?
    var positions:[String:FigurePosition]?
    var isFree:Bool {freeform == true}
    var validPositions:Bool {
        guard let positions else {return !isFree || figures.isEmpty}
        return positions.values.allSatisfy(\.valid) &&
            (!isFree || figures.allSatisfy{positions[$0.id.uuidString] != nil})
    }
    var gapX:Double { horizontalGap ?? 24 }
    var gapY:Double { verticalGap ?? 24 }
    var fontScale:Double { min(2.0,max(0.7,textScale ?? 1.0)) }
    var advanced:Bool {
        columns > 4 || horizontalGap != nil || verticalGap != nil || textScale != nil || freeform != nil ||
        positions != nil || figures.contains{ $0.overlay != nil || $0.map != nil || $0.mode != nil }
    }
}

struct WSPImport: Decodable {
    let document: Project?
    let warnings, missing, differences: [String]
    let checked: Int
}

// Keep presentation out of Gate and TubeStrategy. Their equality is used to
// decide whether saved memberships and fitted analyses are still current.
struct GatePlot: Codable, Equatable {
    let x, y: String
    let scales: [String:String]
    let ranges: [String:[Double]]?
    let full, fit: Bool?
    let histogram, density: Bool
    let mode: HistogramMode?
    let axes: GateAxes?

    init(_ doc:Project) {
        x = doc.x; y = doc.y
        scales = doc.scales; ranges = doc.ranges
        full = doc.fullRange; fit = doc.fitGate
        histogram = doc.isHistogram; density = doc.density; mode = doc.histogramMode
        axes = doc.gateAxes?.gate == doc.focus ? doc.gateAxes : nil
    }

    func apply(to doc:inout Project) {
        doc.x = x; doc.y = y
        doc.scales = scales; doc.ranges = ranges
        doc.fullRange = full; doc.fitGate = fit
        doc.isHistogram = histogram; doc.histogramMode = mode; doc.density = density
        if let id = axes?.embedding, doc.embeddings?.contains(where:{$0.id == id && $0.options.indices.contains(doc.selected)}) != true {
            doc.gateAxes = nil
        } else { doc.gateAxes = axes }
    }
}

struct GatePlots: Codable, Equatable {
    // A population can have several children drawn on different planes.
    var populations = [String:GatePlot]()
    var drawings = [String:GatePlot]()
}

struct Project: Codable, Equatable {
    var schema = 2
    var paths: [String] = []
    var fingerprints: [String] = []
    var mode = "auto"
    var exclusions:[String:AcquisitionFilter]?
    var residual: Adjustment?
    var tubeModes: [String:String]?
    var wspMatrices: [String:Adjustment]?
    var wspTime: [String:WSPTimeAxis]?
    var wspScales: [String:String]?
    var wspGroups: [String:[String]]?
    var sampleGroups: [String:String]?
    var biologicalIDs: [String:String]?
    // Named groups survive when the last sample moves out. Legacy projects
    // have only fingerprint assignments and keep their original palette.
    var sampleGroupColors: [String:UInt32]?
    var sampleGroupOrder: [String]?
    var comparisonOrder:[String]?
    var groupNames:[String] { fingerprints.map { sampleGroups?[$0] ?? "" } }
    mutating func setGroup(_ name:String, for indices:Set<Int>) {
        let clean = name.trimmingCharacters(in:.whitespacesAndNewlines)
        var groups = sampleGroups ?? [:]
        for i in indices where fingerprints.indices.contains(i) {
            groups[fingerprints[i]] = clean.isEmpty ? nil : clean
        }
        sampleGroups = groups.isEmpty ? nil : groups
    }
    var wspSource: String?
    var wspReview: [String]?
    var fullRange: Bool?
    // This view temporarily overrides the tube range and any manual limits.
    var fitGate: Bool?
    var scales: [String:String] = [:]
    var gates: [Gate] = []
    var tubeGates: [String:TubeStrategy]?
    var gatePlots: [String:GatePlots]?
    private func plotScope(_ i:Int) -> String {strategy(i) == nil ? "shared" : fingerprints[i]}
    var activePlots:GatePlots {
        get { gatePlots?[plotScope(selected)] ?? GatePlots() }
        set {
            if gatePlots == nil {gatePlots = [:]}
            let scope = plotScope(selected)
            gatePlots?[scope] = newValue
        }
    }
    mutating func rememberPlot() {
        guard !x.isEmpty, !y.isEmpty, hasPopulation(focus) else {return}
        activePlots.populations[focus] = GatePlot(self)
    }
    mutating func restorePlot() {
        gateAxes = nil
        if let saved = activePlots.populations[focus] {
            saved.apply(to:&self)
            return
        }
        // Legacy projects only know the transforms frozen into each rule.
        let own = activeGates.first{$0.id == focus}
        let child = activeGates.first{$0.parent == focus && $0.kind != "membership"}
        guard let gate = (wspSource == nil ? own ?? child : child ?? own), gate.kind != "membership" else {return}
        self = plane(for:focus,definedBy:gate)
    }
    mutating func selectPopulation(sample:Int? = nil, focus target:String? = nil) {
        let i = sample ?? selected
        let name = target ?? focus
        let destination = hasPopulation(name,in:i) ? name : "All"
        let change = destination != focus || plotScope(i) != plotScope(selected)
        if change {rememberPlot()}
        selected = i; focus = destination
        if change {restorePlot()}
    }
    func strategy(_ i: Int) -> TubeStrategy? {
        fingerprints.indices.contains(i) ? tubeGates?[fingerprints[i]] : nil
    }
    func gatesFor(_ i: Int) -> [Gate] { strategy(i)?.gates ?? gates }
    func ancestry(_ id: String,_ i: Int) -> [Gate] {
        var name = id, result = [Gate]()
        let tree = gatesFor(i)
        while name != "All", let gate = tree.first(where:{$0.id == name}), result.count < tree.count {
            result.append(gate); name = gate.parent
        }
        return result
    }
    func hasPopulation(_ id:String) -> Bool {hasPopulation(id,in:selected)}
    func hasPopulation(_ id:String,in i:Int) -> Bool {
        if id == "All" { return true }
        let chain = ancestry(id,i)
        return chain.last?.parent == "All" && chain.allSatisfy { g in
            g.kind != "membership" || g.members?[fingerprints[i]] != nil
        }
    }
    var independent: Bool { strategy(selected) != nil }
    var activeGates: [Gate] {
        get { gatesFor(selected) }
        set {
            if independent { tubeGates?[fingerprints[selected]]?.gates = newValue }
            else { gates = newValue }
        }
    }
    var activeHistograms: Set<String>? {
        get { independent ? strategy(selected)?.histogramIDs : histogramGateIDs }
        set {
            if independent { tubeGates?[fingerprints[selected]]?.histogramIDs = newValue }
            else { histogramGateIDs = newValue }
        }
    }
    mutating func restoreFocus() {
        if !hasPopulation(focus) { focus = "All" }
    }
    // Copy the shared tree on the first edit, even if more tubes are still
    // being imported. Subsequent edits only touch this sample's fingerprint.
    mutating func beginLocalGateEdit() {
        if !independent && fingerprints.indices.contains(selected) { isolate(true) }
    }
    mutating func isolate(_ enabled: Bool) {
        let sha = fingerprints[selected]
        if enabled {
            schema = max(3,schema)
            let shared = gatePlots?["shared"]
            gatePlots?[sha] = shared
            var saved = tubeGates ?? [:]
            saved[sha] = TubeStrategy(gates:activeGates,histogramIDs:activeHistograms)
            tubeGates = saved
        } else {
            gatePlots?[sha] = nil
            tubeGates?[sha] = nil
            if tubeGates?.isEmpty == true { tubeGates = nil }
        }
        restoreFocus()
    }
    var embeddings: [Embedding]?
    var selectedEmbedding: UUID?
    var gateAxes: GateAxes?
    var clusterRuns: [ClusterRun]?
    var selectedCluster: UUID?
    var clusterReference: ClusterReference?
    var cluster: ClusterRun? { clusterRuns?.first{$0.id == selectedCluster} ?? clusterRuns?.last }
    var embeddingIndex: Int? { embeddings?.firstIndex{$0.id == selectedEmbedding} ?? embeddings?.indices.last }
    mutating func keepExploration(from doc:Project) {
        embeddings = doc.embeddings; selectedEmbedding = doc.selectedEmbedding
        clusterRuns = doc.clusterRuns; selectedCluster = doc.selectedCluster; clusterReference = doc.clusterReference
        if clusterRuns != nil { schema = max(schema,5) }
    }
    var reports: [String:Report]?
    var cycleRuns: [Report]?
    var selectedCycle: Int?
    var cycleResults: [Report] { cycleRuns ?? reports?[Panel.cycle.rawValue].map { [$0] } ?? [] }
    var cycleIndex: Int? {
        if let selectedCycle, cycleResults.indices.contains(selectedCycle) { return selectedCycle }
        return cycleResults.indices.last
    }
    mutating func keepResults(from doc:Project) {
        keepExploration(from:doc)
        biologicalIDs = doc.biologicalIDs
        tables = doc.tables; selectedTable = doc.selectedTable
        reports = doc.reports; cycleRuns = doc.cycleRuns; selectedCycle = doc.selectedCycle
        schema = max(schema,doc.schema)
        // Undo can restore a matrix that predates the first fit.
        if embeddings?.contains(where: { $0.residual != residual }) == true { schema = max(schema,7) }
    }
    var tables: [StatTable]?
    var selectedTable: UUID?
    var currentTable: StatTable? { tables?.first { $0.id == selectedTable } ?? tables?.first }
    func reportFor(_ tab: Panel) -> Report? {
        if tab == .cycle, let cycleIndex { return cycleResults[cycleIndex] }
        if tab == .clusters, let cluster { return cluster.report }
        if tab == .statistics, let table = currentTable { return table.report }
        return reports?[tab.rawValue]
    }
    var board: [Int]?
    // Schema 3 kept the first layout directly on the project. Migrate on the
    // first edit so simply opening an older document leaves it unchanged.
    var figures: [Figure]?
    var layoutColumns: Int?
    var layoutPages: [LayoutPage]?
    var selectedLayout: UUID?
    var pages: [LayoutPage] {
        layoutPages ?? [LayoutPage(id:LayoutPage.firstID,name:"",figures:figures ?? [],
                                   columns:min(4,max(1,layoutColumns ?? 2)))]
    }
    var currentLayout: LayoutPage {
        get { pages.first { $0.id == selectedLayout } ?? pages[0] }
        set {
            var list = pages
            if let i = list.firstIndex(where:{$0.id == newValue.id}) { list[i] = newValue }
            else { list.append(newValue) }
            setPages(list,active:newValue.id)
        }
    }
    var columns: Int { currentLayout.columns }
    mutating func setPages(_ list: [LayoutPage], active: UUID) {
        guard list.contains(where:{$0.id == active}) else {return}
        layoutPages = list; selectedLayout = active
        figures = nil; layoutColumns = nil; schema = max(list.contains(where:{$0.advanced}) ? 6 : 4,schema)
    }
    mutating func keepLayouts(from doc: Project) {
        figures = doc.figures; layoutColumns = doc.layoutColumns
        layoutPages = doc.layoutPages; selectedLayout = doc.selectedLayout
        if layoutPages != nil { schema = max(4,schema) }
        if doc.schema >= 6 { schema = max(schema,6) }
    }
    var selected = 0
    var focus = "All"
    var x = "", y = ""
    var density = true
    var ranges: [String:[Double]]?
    var pointSize: Double?
    var plotScale: Double?
    // Optional display settings preserve compatibility with existing schema-2 projects.
    var histogramMode:HistogramMode?
    var histogram: Bool?
    var histogramGateIDs: Set<String>?
    var isHistogram: Bool {
        get { histogram == true }
        set { histogram = newValue ? true : nil }
    }
    var zoom: Double { min(1,max(0.60,plotScale ?? 1)) }
    var dotSize: Double { min(2,max(0.6,pointSize ?? 1)) }
    func wspScale(for channel: String) -> String? {
        if let s = wspScales?[channel], s.hasPrefix("wsp:") { return s }
        if let s = scales[channel], s.hasPrefix("wsp:") { return s }
        for g in activeGates {
            if g.x == channel, let s = g.xScale, s.hasPrefix("wsp:") { return s }
            if g.y == channel, let s = g.yScale, s.hasPrefix("wsp:") { return s }
        }
        return nil
    }
    func visibleGate(_ original: Gate) -> Gate? {
        guard original.parent == focus, original.kind != "membership" else { return nil }
        var g = original
        if g.kind == "rangeY", isHistogram, g.y == x {
            g.kind = "rangeX"; g.x = x; g.xScale = g.yScale
        }
        if g.kind == "rangeX" { return g.x == x && g.xScale == scales[x] ? g : nil }
        if isHistogram { return nil }
        if g.kind == "rangeY" { return g.y == y && g.yScale == scales[y] ? g : nil }
        return g.x == x && g.y == y && g.xScale == scales[x] && g.yScale == scales[y] ? g : nil
    }

    mutating func shareActiveTree(keepingOverrides: Bool = false) {
        let active = activeGates, histograms = activeHistograms
        rememberPlot()
        let plots = activePlots
        gatePlots?["shared"] = plots
        gates = active
        histogramGateIDs = histograms
        if keepingOverrides {
            isolate(false)
        } else {
            tubeGates = nil
            gatePlots = ["shared":plots]
        }
        restoreFocus()
    }
    // Root through the focused gate followed by its complete subtree.
    var lineage: [(String,Int)] {
        let lookup = Dictionary(uniqueKeysWithValues:activeGates.map {($0.id,$0.parent)})
        var ancestors = [String]()
        var node = focus
        while let parent = lookup[node], !ancestors.contains(parent) {
            ancestors.append(parent); node = parent
        }
        return ancestors.reversed().enumerated().map {($0.element,$0.offset)} +
            orderedTree(focus,level:ancestors.count)
    }
    func plane(for population: String, definedBy gate: Gate) -> Project {
        var d = self
        d.focus = population
        let plots = activePlots
        if let saved = plots.drawings[gate.id] ?? plots.populations[population] {
            saved.apply(to:&d)
        } else if wspSource == nil && (focus != population || gate.id == population) {
            // No recorded limits in an older project. Do not reuse the
            // outgoing population's crop for an unrelated gate.
            d.ranges = nil; d.fitGate = nil; d.fullRange = nil
        }
        d.gateAxes = nil
        d.x = gate.x; d.y = gate.y
        for (name,scale) in [(gate.x,gate.xScale),(gate.y,gate.yScale)] {
            if let scale, d.scales[name] != scale {
                d.scales[name] = scale
                d.ranges?[name] = nil
            }
        }
        if d.ranges?.isEmpty == true {d.ranges = nil}
        d.isHistogram = gate.kind == "rangeX" && activeHistograms?.contains(gate.id) == true
        return d
    }
    func orderedTree(_ parent: String = "All", level: Int = 0) -> [(String, Int)] {
        [(parent, level)] + activeGates.filter { $0.parent == parent &&
            ($0.kind != "membership" || $0.members?[fingerprints[selected]] != nil)
        }.flatMap { orderedTree($0.id, level: level + 1) }
    }
    mutating func deleteBranch(_ id: String) {
        guard let node = activeGates.first(where: { $0.id == id }) else { return }
        var removed = Set([id])
        for gate in activeGates where removed.contains(gate.parent) { removed.insert(gate.id) }
        activeGates.removeAll { removed.contains($0.id) }
        activeHistograms?.subtract(removed)
        if activeHistograms?.isEmpty == true { activeHistograms = nil }
        if gatePlots != nil {
            var plots = activePlots
            for name in removed {
                plots.populations[name] = nil
                plots.drawings[name] = nil
            }
            activePlots = plots
        }
        if removed.contains(focus) { focus = node.parent; restorePlot() }
    }
    static func validated(_ input: Project) throws -> Project {
        var doc = input
        guard ((2...7).contains(doc.schema) || doc.schema == 9), !doc.paths.isEmpty, doc.paths.count == doc.fingerprints.count,
              doc.paths.indices.contains(doc.selected), doc.fingerprints.allSatisfy({ $0.count == 64 }),
              doc.paths.allSatisfy({ $0.hasPrefix("/") && $0.lowercased().hasSuffix(".fcs") })
        else { throw Failure("项目版本或样本记录无效") }
        if let groups = doc.sampleGroups, !Set(groups.keys).isSubset(of:doc.fingerprints) ||
            groups.values.contains(where:{$0.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty}) {
            throw Failure("Invalid sample groups")
        }
        if let colors = doc.sampleGroupColors, colors.contains(where:{
            $0.key.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || $0.value > 0xffffff
        }) {throw Failure("Invalid group palette")}
        if let filters = doc.exclusions, !Set(filters.keys).isSubset(of:doc.fingerprints) || !filters.values.allSatisfy(\.valid) {
            throw Failure("Invalid acquisition filter")
        }
        if let modes = doc.tubeModes, !Set(modes.keys).isSubset(of:doc.fingerprints) ||
            !modes.values.allSatisfy({ ["auto","raw"].contains($0) }) {
            throw Failure("Invalid sample compensation settings")
        }
        if let matrices = doc.wspMatrices, !Set(matrices.keys).isSubset(of:doc.fingerprints) {
            throw Failure("Unknown matrix sample")
        }
        if let clocks = doc.wspTime, !Set(clocks.keys).isSubset(of:doc.fingerprints) {
            throw Failure("Unknown WSP time axis sample")
        }
        // Earlier projects cleared all fits on matrix changes, so the project
        // matrix is the original one for every surviving legacy embedding.
        if doc.schema < 7, doc.residual != nil, var maps = doc.embeddings {
            for i in maps.indices { maps[i].residual = doc.residual }
            doc.embeddings = maps
        }
        for run in doc.embeddings ?? [] { try run.validate(doc) }
        for report in doc.cycleRuns ?? [] {
            guard report.options.kind == .cycle, report.options.features.count == 1 else {
                throw Failure("Invalid cycle result")
            }
            try report.result.validate(report.options,doc)
        }
        for (key,report) in doc.reports ?? [:] {
            guard key == report.options.kind.rawValue else {throw Failure("Invalid analysis type")}
            try report.result.validate(report.options,doc)
        }
        if doc.clusterRuns == nil, let report = doc.reports?.removeValue(forKey:"clusters") {
            let run = ClusterRun(report,doc,name:"K-means 1")
            doc.clusterRuns = [run]; doc.selectedCluster = run.id; doc.schema = max(doc.schema,5)
        }
        let runs = doc.clusterRuns ?? []
        guard Set(runs.map(\.id)).count == runs.count else {throw Failure("Duplicate cluster run")}
        for run in runs {
            try run.result.validate(run.options,doc)
            guard run.options.kind == .clusters, run.heatmap.valid(for:run.options),
                  run.parents.count == run.options.indices.count,
                  run.fingerprints == run.options.indices.map({doc.fingerprints[$0]})
            else {throw Failure("Invalid cluster source")}
        }
        if let ref = doc.clusterReference {
            guard let run = runs.first(where:{$0.id == ref.run}), !ref.groups.isEmpty,
                  ref.groups.allSatisfy({(0..<run.options.k).contains($0)}) else {throw Failure("Invalid reference")}
        }
        if doc.tables == nil, let legacy = doc.reports?.removeValue(forKey:"statistics") {
            let table = StatTable(name:"Statistics",options:legacy.options,result:legacy.result)
            doc.tables = [table]; doc.selectedTable = table.id; doc.schema = max(3,doc.schema)
        }
        if let tables = doc.tables {
            guard Set(tables.map(\.id)).count == tables.count else { throw Failure("Invalid tables") }
            for table in tables {
                guard table.options.kind == .statistics, table.options.indices.allSatisfy(doc.paths.indices.contains)
                else {throw Failure("Invalid statistics samples")}
                try table.result?.validate(table.options,doc)
            }
        }
        let pages = doc.pages, figures = pages.flatMap(\.figures)
        guard !pages.isEmpty, Set(pages.map(\.id)).count == pages.count,
              pages.allSatisfy({ (1...8).contains($0.columns) && (0...150).contains($0.gapX) &&
                (0...150).contains($0.gapY) && $0.validPositions }),
              Set(figures.map(\.id)).count == figures.count,
              figures.allSatisfy({ doc.fingerprints.contains($0.sha) && $0.x != $0.y &&
                  doc.scales[$0.x] != nil && doc.scales[$0.y] != nil })
        else { throw Failure("Invalid layout") }
        for item in figures {
            if let style = item.overlay {
                let layers = style.layers
                guard !layers.isEmpty, item.map == nil, layers[0].sha == item.sha, layers[0].gate == item.gate,
                      Set(layers.map(\.id)).count == layers.count,
                      layers.allSatisfy({doc.fingerprints.contains($0.sha) && (0...1).contains($0.opacity)})
                else {throw Failure("Invalid overlay")}
            }
            if let map = item.map {
                let f = map.filter
                guard f.x != f.y, doc.scales[f.x] != nil,doc.scales[f.y] != nil,
                      f.channel.isEmpty || doc.scales[f.channel] != nil,
                      f.group == nil || (f.tube == nil && map.gateOnly != true),
                      f.tube.map(doc.paths.indices.contains) != false,
                      map.gateOnly != true || (f.gate != nil && f.tube != nil && map.groups == nil),
                      (0...max(doc.paths.count,65)).contains(map.legendSlots),
                      map.groups?.allSatisfy({(0..<64).contains($0)}) != false,
                      map.groups == nil || f.color == MapFilter.byCluster || f.color == MapFilter.byGroup,
                      (f.color == MapFilter.byCluster || map.groups != nil) == (map.cluster != nil)
                else {throw Failure("Invalid UMAP source")}
            }
        }
        if let board = doc.board, !board.allSatisfy(doc.paths.indices.contains) || Set(board).count != board.count {
            throw Failure("Invalid workspace")
        }
        return doc
    }

}

struct Channel: Codable, Identifiable {
    let name, marker, role: String
    var unit:String?
    var compensated:Bool?
    var id: String { name }
    // Never rename the detector key used by gates, matrices and analysis.
    var displayName:String {
        role == "signal" && compensated == true && !name.lowercased().hasPrefix("comp-") ? "Comp-" + name : name
    }
    var label: String {
        if role == "time" {return name + " (" + (unit ?? "ticks") + ")"}
        return marker.isEmpty ? displayName : "\(marker)  ·  \(displayName)"
    }
}
struct Stat: Codable, Identifiable, Equatable {
    var gate_id: String
    let parent_id: String?
    let count, parent_count: Int
    let pct_parent, pct_all: Double?
    var id: String { gate_id }
}
struct Sample: Codable {
    let file, sha, version: String
    var acquired:Int?
    var pending:Bool?
    var automatic, matrixSource:String?
    var compensated:[String]?
    var stats: [Stat]
    var label: String { (file as NSString).deletingPathExtension }
}
struct Tick: Codable { let label: String; let position: Double }
struct MapColorScale: Decodable, Equatable {
    let channel, scale: String
    let values: [Double]
    let inset: Double
}
struct Domain: Codable {
    let low, high: Double
    let minimum, maximum: Double
    let ticks: [Tick]
    var minorTicks: [Double]?
    var rail: [Double]?
    var tubeRange: Bool?
    func value(_ fraction: Double) -> Double { low + fraction * (high-low) }
    func fraction(_ value: Double) -> Double { (value-low)/(high-low) }
}
struct Frame: Codable {
    let histogram: [Int]
    let pointCount: Int
    var piled, histogramPiled: Int?
    let axes: [Domain]
    let count: Int
    var samples: [Sample]
    var hasPendingSamples: Bool { samples.contains { $0.pending == true } }
    let channels: [Channel]
    func label(_ name:String, for samples:[Sample]) -> String {
        guard var channel = channels.first(where:{$0.name == name}) else { return name }
        let count = samples.filter { $0.compensated?.contains(name) == true }.count
        channel.compensated = count > 0 && count == samples.count
        return channel.label
    }
    let x, y: String
    let scales: [String:String]
    var pointToken: String?
    var points = Data()
    var needsAxisRefresh = false
    // The XY file keeps one slot per gate row, including offscreen events.
    func visibleCount(histogram showingHistogram: Bool) -> Int {
        count - outsideCount(histogram:showingHistogram)
    }
    func outsideCount(histogram showingHistogram: Bool) -> Int {
        showingHistogram ? (histogramPiled ?? 0) : (piled ?? 0)
    }
    enum CodingKeys: String, CodingKey { case histogram, pointCount, piled, histogramPiled, axes, count, samples, channels, x, y, scales, pointToken }
    func applying(to original: Project) -> Project {
        var doc = original
        doc.fingerprints = samples.map(\.sha)
        doc.x = x; doc.y = y; doc.scales = scales
        for i in doc.gates.indices { doc.gates[i].freezeAxes(scales) }
        for sha in doc.tubeGates?.keys.map({$0}) ?? [] {
            guard var tube = doc.tubeGates?[sha] else { continue }
            for i in tube.gates.indices { tube.gates[i].freezeAxes(scales) }
            doc.tubeGates?[sha] = tube
        }
        if scales.values.contains("wide") || scales.values.contains("scatterAsinh") { doc.schema = max(3,doc.schema) }
        return doc
    }
}
