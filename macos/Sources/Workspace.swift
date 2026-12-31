import SwiftUI
import UniformTypeIdentifiers

enum InterfaceLanguage: String {
    case english = "en", chinese = "zh-Hans"
    static let preferenceKey = "CytoRhytm.interfaceLanguage"
    static func preferred(_ languages:[String], saved:String?) -> InterfaceLanguage {
        if let saved, let choice = Self(rawValue:saved) {return choice}
        for language in languages {
            switch Locale(identifier:language).language.languageCode?.identifier {
            case "zh": return .chinese
            case "en": return .english
            default: continue
            }
        }
        return .english
    }
    static var launch: InterfaceLanguage {
        preferred(Locale.preferredLanguages, saved:UserDefaults.standard.string(forKey:preferenceKey))
    }
}

enum Tool: String, CaseIterable {
    case rectangle, ellipse, polygon, lasso, quadrant, rangeX, rangeY
    var kind: String { rawValue }
    var symbol: String {
        switch self {
        case .rectangle: return "rectangle"
        case .ellipse: return "oval"
        case .polygon: return "pentagon"
        case .lasso: return "lasso"
        case .quadrant: return "square.split.2x2"
        case .rangeX: return "arrow.left.and.right.square"
        case .rangeY: return "arrow.up.and.down.square"
        }
    }
    var key: String {
        switch self {
        case .rectangle: return "R"
        case .ellipse: return "E"
        case .polygon: return "P"
        case .lasso: return "L"
        case .quadrant: return "Q"
        case .rangeX: return "X"
        case .rangeY: return "Y"
        }
    }
    func title(_ m: Workspace) -> String {
        switch self {
        case .rectangle: return m.tr("Rectangle","矩形")
        case .ellipse: return m.tr("Ellipse","椭圆")
        case .polygon: return m.tr("Polygon","多边形")
        case .lasso: return m.tr("Lasso","自由套索")
        case .quadrant: return m.tr("Quadrants","象限")
        case .rangeX: return m.tr("X range","X 区间")
        case .rangeY: return m.tr("Y range","Y 区间")
        }
    }
    func hint(_ m: Workspace) -> String {
        switch self {
        case .rectangle,.ellipse: return m.tr("Drag to select. Drag a handle to refine.","拖动圈选，拖动控制点微调")
        case .polygon: return m.tr("Click to add points. Press Return to close.","逐点单击，按回车闭合")
        case .lasso: return m.tr("Trace a shape and release to close it.","按住鼠标沿轮廓拖动，松开闭合")
        case .quadrant: return m.tr("Click to add all four, or press 1–4 first for a single quadrant.","单击创建四象限，或先按 1–4 选择单个象限")
        case .rangeX: return m.tr("Drag horizontally to set an X range.","横向拖动选择 X 区间")
        case .rangeY: return m.tr("Drag vertically to set a Y range.","纵向拖动选择 Y 区间")
        }
    }
}

/// The parent is always viewed on the channel pair used to define the active gate.
/// Keep its small bitmap and coordinate system, never a second table of events.
struct ParentPreview {
    var source: Project
    var gate: Gate
    let axes: [Domain]
    let count: Int
    let image: CGImage?
    let histogram: [Int]?
}

// Only the progress row observes frequent training updates, not the plots and tables.
final class AnalysisActivity: ObservableObject {
    let name: String
    @Published var update: AnalysisProgress
    init(_ name: String, _ update: AnalysisProgress) {
        self.name = name
        self.update = update
    }
}

final class Workspace: ObservableObject {
    @Published var language = InterfaceLanguage.launch
    var languageDidChange: (() -> Void)?
    var resetMCPProject:(() -> Void)?
    @Published var cellSuggestions = [UUID:[String:CellTypeSuggestion]]()
    var editEnded:((Bool) -> Void)?
    var trainingEnded:((Bool) -> Void)?
    func tr(_ en: String, _ zh: String) -> String { language == .english ? en : zh }
    func gateLabel(_ id: String) -> String { id == "All" ? tr("All","全部") : id }
    func modeLabel(_ sample:Sample) -> String {
        let mode = project.tubeModes?[sample.sha] ?? project.mode
        let title:String
        switch sample.matrixSource {
        case "explicit": title = tr("WSP matrix","WSP 矩阵")
        case "embedded": title = tr("Embedded matrix applied","已应用文件内补偿")
        default:
            switch mode {
            case "auto":
                switch sample.automatic {
                case "processed": title = tr("Compensated / unmixed","已补偿或已解混")
                case "spectral": title = tr("Spectral · matrix skipped","光谱数据 · 跳过矩阵")
                case "disabled": title = tr("Disabled by FCS","文件标记不补偿")
                case "invalid": title = tr("Invalid matrix · skipped","矩阵异常 · 未应用")
                case "legacy": title = tr("Legacy compensation · skipped","旧版补偿 · 未自动应用")
                case "unscaled": title = tr("Missing scale · check values","缺少放大参数 · 请核对读数")
                case "identity": title = tr("Identity matrix · skipped","单位矩阵 · 未应用")
                default: title = tr("No embedded matrix","无内置矩阵")
                }
            case "raw": title = tr("File values","使用文件原值")
            case "already": title = tr("Compensated","已补偿")
            default: title = tr("Compensated / unmixed","已补偿或已解混")
            }
        }
        return title + (project.residual == nil ? "" : tr(" + adjustment"," + 微调"))
    }
    func setTubeMode(_ mode:String, for sample:Sample) {
        guard busy == nil, !importing, matrixDraft == nil, project.wspSource == nil,
              project.wspMatrices?[sample.sha] == nil,
              let i = project.fingerprints.firstIndex(of:sample.sha),
              [project.mode,"auto","raw"].contains(mode) else {return}
        var doc = project
        var overrides = doc.tubeModes ?? [:]
        overrides[sample.sha] = mode == doc.mode ? nil : mode
        doc.tubeModes = overrides.isEmpty ? nil : overrides
        guard doc.tubeModes != project.tubeModes else {return}
        // Older clients must not silently discard a per-tube override.
        doc.schema = max(doc.schema,9)
        doc.selectPopulation(sample:i)
        load(doc,edit:true) {
            self.note = self.tr("Gates updated. Saved results unchanged.","已重算圈门，已保存的分析结果保持不变")
        }
    }
    func switchLanguage(_ value: InterfaceLanguage) {
        guard busy == nil else { return }
        UserDefaults.standard.set(value.rawValue,forKey:InterfaceLanguage.preferenceKey)
        language = value; note = ""; languageDidChange?()
    }
    private let gateStore = FileManager.default.temporaryDirectory.appendingPathComponent("CytoRhytm-gates-" + UUID().uuidString)
    let bridge:Bridge
    let calculations:BackgroundCalculations
    private var pendingGateWork: Progress?
    let trainingBridge:Bridge
    @Published var umapPreparation = UMAPPreparation.unchecked
    @Published var umapStepsDone = 0
    var umapStarted = Date()
    var umapProcess:Process?
    func shutdownWorkers() {
        cancelUMAPPreparation()
        calculations.worker.shutdown()
        trainingBridge.shutdown()
        bridge.shutdown()
        try? FileManager.default.removeItem(at:gateStore)
    }
    private var trainingRelease:DispatchWorkItem?
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask:[.warning,.critical],queue:.main)
    init() {
        bridge = Bridge(gateStore:gateStore)
        calculations = BackgroundCalculations(gateStore:gateStore)
        trainingBridge = Bridge(background:true,gateStore:gateStore)
        pressure.setEventHandler { [weak self] in
            guard let self else {return}
            self.mapCache.removeAll()
            self.populationCache.removeAll()
            if !self.training { self.cancelTraining() }
        }
        pressure.resume()
    }
    private func releaseAfterIdle() {
        let release = DispatchWorkItem { [weak self] in
            guard let self, !self.training else {return}
            self.trainingBridge.cancel()
        }
        trainingRelease = release
        let seconds: Double = ProcessInfo.processInfo.physicalMemory <= (8 << 30) ? 45 : 180
        DispatchQueue.main.asyncAfter(deadline:.now()+seconds,execute:release)
    }
    var matrixDraft: Adjustment?
    func warmUp() {
        bridge.warmUp()
        bridge.queue.async { _ = self.raster }
    }
    @Published private(set) var batch: ImportBatch?
    var importing: Bool { batch != nil }
    #if UITEST
    var firstTubeMS = 0.0
    #endif
    private lazy var raster = Raster()  // used on the analysis queue
    @Published private(set) var project = Project()
    @Published var tubeSort = SampleTableSort(field:.name)
    private struct TubeOrderKey:Equatable {
        let sort:SampleTableSort
        let paths, fingerprints:[String]
        let groups:[String:String]?
        let order:[String]?
    }
    private var sortedTubes:(TubeOrderKey,[Int])?
    var tubeOrder:[Int] {
        guard let frame else {return []}
        let key = TubeOrderKey(sort:tubeSort,paths:project.paths,fingerprints:project.fingerprints,
                               groups:project.sampleGroups,order:project.sampleGroupOrder)
        if let (last,ids) = sortedTubes, key == last {return ids}
        let ids = project.sampleRows(frame,sort:tubeSort).map(\.id)
        if ids.count == project.paths.count {sortedTubes = (key,ids)}
        return ids
    }
    @Published private(set) var frame: Frame?
    @Published private(set) var image: CGImage?
    @Published private(set) var parentPreview: ParentPreview?
    private(set) var lastAnalysis = Panel.umap
    private var hasToolDrafts = false
    private(set) var toolContext = UUID()
    @Published var comparingGroups = false
    @Published var analysisExportRequest = UUID()
    @Published private(set) var panel = Panel.gating {
        didSet {
            if panel.isAnalysis { lastAnalysis = panel }
            if panel.isTool { hasToolDrafts = true }
        }
    }
    var mapOpen: Bool { panel == .umap }
    @Published private(set) var layoutIssues = [UUID:String]()
    @Published private(set) var layouts: [UUID:BoardTile] = [:]
    var boardWindow: NSWindow?
    weak var workbenchWindow: NSWindow?
    var showMain: (() -> Void)?
    var report: Report? { project.reportFor(panel) }
    @Published var showingExcel = false
    @Published var cleaning = false
    @Published var overlayDraft:Figure?
    @Published var propertiesDraft:Figure?
    @Published private(set) var gateProjection: GateProjection?
    @Published private(set) var projectionError: String?
    @Published private(set) var linked: LinkedMap?
    // Retain only the inputs used by link(), never a whole project with all
    // assignment buffers. Selections can change without a new fit.
    private struct LinkInputs:Equatable {
        let run:Embedding
        let paths, fingerprints:[String]
        let mode:String
        let residual:Adjustment?
        let matrices:[String:Adjustment]?
        let tubeModes:[String:String]?
        let time:[String:WSPTimeAxis]?
        let cluster:UUID?
        let exclusions:[String:AcquisitionFilter]?
        let highlight:[[Gate]]
        init(_ doc:Project,_ run:Embedding,_ filter:MapFilter) {
            self.run = run
            paths = doc.paths; fingerprints = doc.fingerprints; mode = doc.mode
            let source = run.source(doc,highlight:filter.gate)
            tubeModes = source.tubeModes
            residual = source.residual; matrices = source.wspMatrices; time = source.wspTime
            cluster = doc.cluster?.id
            exclusions = filter.gate == nil ? nil : source.exclusions
            highlight = filter.gate.map { gate in run.options.indices.map{source.ancestry(gate,$0)} } ?? []
        }
        // The cluster picker changes labels, never the original channel plane.
        func sameRows(as other:Self) -> Bool {
            paths == other.paths && fingerprints == other.fingerprints && mode == other.mode && tubeModes == other.tubeModes &&
            residual == other.residual && matrices == other.matrices && time == other.time &&
            highlight == other.highlight && (highlight.isEmpty || exclusions == other.exclusions)
        }
    }
    private var mapCache = [(key:LinkInputs,view:LinkedMap)]()
    private var mapFilters = [UUID:MapFilter]()
    private var mapRequest = UUID()
    private var pendingMap:(request:UUID,index:Int,filter:MapFilter)?
    private var populationRequest = UUID()
    private struct SavedPopulation {
        let revision:UUID
        let mapID:UUID?
        let xy, keys:Data?
        let reference:ClusterReference?
        let view:PopulationLink
        func matches(_ map:Embedding?) -> Bool {
            // A UMAP brush does not change the events used in a population plot.
            mapID == map?.id && xy == map?.xy && keys == map?.keys
        }
    }
    private var populationCache = [SavedPopulation]()
    private var viewBudget: Int {
        ProcessInfo.processInfo.physicalMemory <= (8 << 30) ? 48 << 20 : 96 << 20
    }
    private func showPopulation(_ result:PopulationLink) {
        population = result
        populationCache.removeAll { $0.view.id == result.id }
        let map = project.embeddingIndex.flatMap { project.embeddings?[$0] }
        populationCache.insert(SavedPopulation(revision:viewport,mapID:map?.id,xy:map?.xy,keys:map?.keys,
                                               reference:project.clusterReference,view:result),at:0)
        var bytes = 0
        populationCache = Array(populationCache.prefix(3).prefix { entry in
            bytes += entry.view.source.count + entry.view.normalized.count * 16 + 8*LinkedMap.size*LinkedMap.size
            return bytes <= viewBudget || entry.view.id == result.id
        })
    }
    private func resetMaps() {
        mapCache.removeAll(); mapFilters.removeAll(); mapRequest = UUID()
        populationCache.removeAll(); populationRequest = UUID()
        trainingIssue = nil
    }
    private func showMap(_ view:LinkedMap,_ run:Embedding) {
        linked = view
        rememberMap(view,run)
    }
    private func rememberMap(_ view:LinkedMap,_ run:Embedding) {
        mapFilters[run.id] = view.filter
        // Keep recent scopes and colorings, but never an old selection or refit.
        mapCache.removeAll { $0.key.run.id == run.id &&
            ($0.key.run != run || ($0.view.filter == view.filter && $0.key.cluster == project.cluster?.id)) }
        mapCache.insert((LinkInputs(project,run,view.filter),view),at:0)
        // Keep at most three views, or just the active one for a huge fit.
        var bytes = 0
        mapCache = Array(mapCache.prefix(3).prefix { entry in
            let active = bytes == 0
            bytes += 8*LinkedMap.size*LinkedMap.size + entry.view.source.count +
                8*(entry.view.normalized.count + entry.view.clusterIDs.count)
            return active || bytes <= viewBudget
        })
    }
    @Published private(set) var population: PopulationLink?
    @Published private var pendingPopulation: (id:UUID, filter:PopulationFilter)?
    func requestedFilter(_ link:PopulationLink) -> PopulationFilter {
        if calculations.contains(.population), let pendingPopulation, pendingPopulation.id == link.id {
            return pendingPopulation.filter
        }
        return link.filter
    }
    var copyExploration = false
    @Published var editingExploration = false
    @Published var backend = ""
    @Published private var planeTool = Tool.rectangle
    var tool: Tool { project.isHistogram ? .rangeX : planeTool }
    @Published var gateNaming: GateNaming?
    @Published private(set) var region = 0
    var draggingPlot = false {
        didSet { if !draggingPlot { scheduleAxisRefresh() } }
    }
    @Published var polygon: [CGPoint] = [] {
        didSet { if polygon.isEmpty { scheduleAxisRefresh() } }
    }
    @Published var draft: Gate?
    // Keep the proposed geometry separate from the committed tree and undo history.
    @Published private(set) var pendingMove: Gate?
    @Published var busy: String?
    // Replay view choices against the newly committed tree, never the snapshot
    // from the click. Consecutive changes to the same control keep the last.
    private enum ViewChoice { case sample, focus, x, y, panel, style, tool, axes, range, zoom, parent }
    private var choices: [(ViewChoice, () -> Void)] = []
    private var acceptingChoices = false
    var canNavigate: Bool { busy == nil || acceptingChoices }
    private func deferChoice(_ key:ViewChoice,_ action:@escaping (Workspace)->Void) -> Bool {
        if let request = gateNaming {
            // A click on another view accepts the current valid name, just like Return.
            let region = request.editedRegion ?? request.initialRegion
            let name = request.editedName ?? request.suggested(region)
            guard request.available(name,region:region), request.pending || request.count(region) > 0 else {return true}
            finishNaming(request,name:name,region:region)
        }
        guard busy != nil else {return false}
        if acceptingChoices {
            choices.removeAll { $0.0 == key }
            choices.append((key,{ [weak self] in if let self {action(self)} }))
        }
        return true
    }
    private func resumeChoices() {
        while busy == nil && gateNaming == nil && !choices.isEmpty {
            choices.removeFirst().1()
        }
    }
    @Published private var foregroundActivity: AnalysisActivity?
    @Published private var trainingActivity: AnalysisActivity?
    @Published var trainingIssue: String?
    var analysisActivity: AnalysisActivity? { foregroundActivity ?? trainingActivity }
    var training: Bool { trainingActivity != nil }
    @Published var note = ""
    @Published var failure: String?
    @Published var managingStorage = false
    @Published var savedURL: URL?
    @Published var lastSaved = Project()
    @Published var history: [Project] = []
    @Published var exportURL: URL?
    @Published var viewport = UUID()
    @Published var selectedOutline: String?
    @Published var renameRequest = UUID()
    @Published var copyHeatmapRequest = UUID()
    #if UITEST
    let heatmapPasteboard = NSPasteboard.withUniqueName()
    #endif
    var dirty: Bool { project != lastSaved }
    var sample: Sample? {
        guard let frame, frame.samples.indices.contains(project.selected) else { return nil }
        return frame.samples[project.selected]
    }
    #if UITEST
    var lastJobMS = 0.0
    var displayedComparison: GroupComparisonResult?
    #endif
    func job<T>(_ status: String, interactive:Bool = false, onError: ((Error) -> Void)? = nil, work: @escaping (Int) throws -> T, apply: @escaping (T) -> Void) {
        guard busy == nil else { return }
        #if UITEST
        let start = DispatchTime.now().uptimeNanoseconds
        #endif
        acceptingChoices = interactive
        busy = status; note = ""; exportURL = nil
        let token = bridge.ticket()
        bridge.queue.async {
            let result = Result { try work(token) }
            DispatchQueue.main.async {
                guard self.bridge.ticket() == token else { return }
                if self.foregroundActivity != nil { self.foregroundActivity = nil }
                self.acceptingChoices = false
                self.busy = nil
                let completed = self.editEnded
                self.editEnded = nil
                defer { self.resumeChoices() }
                switch result {
                case .success(let value):
                    apply(value)
                    completed?(true)
                    #if UITEST
                    self.lastJobMS = Double(DispatchTime.now().uptimeNanoseconds - start)/1_000_000
                    #endif
                case .failure(let error):
                    completed?(false)
                    self.choices.removeAll()
                    if let onError { onError(error) } else { self.failure = error.localizedDescription }
                }
            }
        }
    }
    func analysisProgress(_ name: String, _ token: Int, worker:Bridge? = nil) -> (AnalysisProgress) -> Void {
        let engine = worker ?? bridge
        let notify: (AnalysisProgress) -> Void = { update in
            DispatchQueue.main.async {
                guard engine.ticket() == token else { return }
                if engine === self.trainingBridge {
                    guard let activity = self.trainingActivity else { return }
                    if activity.name == name { activity.update = update }
                    else { self.trainingActivity = AnalysisActivity(name, update) }
                } else if engine === self.bridge && self.busy != nil {
                    if let activity = self.foregroundActivity, activity.name == name {
                        activity.update = update
                    } else { self.foregroundActivity = AnalysisActivity(name, update) }
                }
            }
        }
        notify(AnalysisProgress(stage:"start"))
        return notify
    }

    // The training worker has its own pipes, scratch directory and cancellation
    // generation. Navigation and gate edits keep using the interactive worker.
    func train<T>(_ name:String, work:@escaping (Bridge,Int) throws -> T,
                          apply:@escaping (T,Bool) -> Void) {
        guard !training, busy == nil, !importing else {return}
        trainingRelease?.cancel()
        let snapshot = project, initialPanel = panel, view = viewport
        let worker = trainingBridge, token = worker.ticket()
        trainingIssue = nil
        trainingActivity = AnalysisActivity(name,AnalysisProgress(stage:"start"))
        note = ""
        worker.queue.async {
            let result = Result { try work(worker,token) }
            DispatchQueue.main.async {
                self.finishTraining(result,token,snapshot,initialPanel,view,apply)
            }
        }
    }

    private func finishTraining<T>(_ result:Result<T,Error>, _ token:Int, _ before:Project,
                                   _ origin:Panel, _ view:UUID, _ apply:@escaping (T,Bool)->Void) {
        guard training, trainingBridge.ticket() == token else {return}
        // A foreground render owns an earlier project snapshot until it commits.
        guard busy == nil, !importing, gateNaming == nil else {
            DispatchQueue.main.asyncAfter(deadline:.now()+0.05) {
                self.finishTraining(result,token,before,origin,view,apply)
            }
            return
        }
        let method = trainingActivity?.name ?? ""
        let completed = trainingEnded
        trainingEnded = nil
        defer {completed?(false)}
        trainingActivity = nil
        releaseAfterIdle()
        guard project.fingerprints == before.fingerprints, project.paths == before.paths,
              project.mode == before.mode, project.tubeModes == before.tubeModes, project.residual == before.residual,
              project.wspMatrices == before.wspMatrices, project.wspTime == before.wspTime else {
            staleTraining()
            return
        }
        switch result {
        case .failure(let e):
            // A completed engine error leaves the verified inputs available for
            // another attempt. Discard a broken pipe or malformed response.
            if !(e is AnalysisFailure) { cancelTraining() }
            trainingIssue = method + " · " + message(e.localizedDescription)
            failure = e.localizedDescription
        case .success(let output):
            apply(output, panel == origin && view == viewport && project == before &&
                  polygon.isEmpty && draft == nil)
        }
    }
    private func staleTraining() {
        note = tr("Analysis inputs changed. Run again to update the result.",
                  "分析数据或父门已更改，未采用旧结果，请重新计算。")
    }
    func cancelTraining() {
        trainingRelease?.cancel()
        trainingBridge.cancel()
        guard training else { return }
        trainingEnded?(true)
        trainingEnded = nil
        trainingActivity = nil
        note = tr("Cancelled. Previous results retained.","已取消，保留上一次结果")
    }
    func cancelActivity() {
        if foregroundActivity != nil { cancel() } else { cancelTraining() }
    }
    func cancel() {
        guard !savingProject else { return }
        guard busy != nil else {
            if training { cancelTraining() } else { calculations.cancel() }
            return
        }
        if importing { batch = nil }
        choices.removeAll(); acceptingChoices = false
        editEnded?(false); editEnded = nil
        bridge.cancel()
        gateNaming = nil
        foregroundActivity = nil
        busy = nil; note = self.tr("Cancelled. Previous results retained.","已取消，保留上一次结果")
        clearDraft()
    }
    func clearDraft() {
        if pendingMove != nil { pendingMove = nil }
        selectedOutline = nil; draft = nil; polygon = []; region = 0
    }
    func moving(_ gate: Gate) -> Bool {
        guard let moved = pendingMove else { return false }
        return gate.id == moved.id || (moved.quadrantGroup != nil && gate.quadrantGroup == moved.quadrantGroup)
    }
    func displayedGate(_ gate: Gate) -> Gate? {
        guard let moved = pendingMove, moving(gate) else { return project.visibleGate(gate) }
        if gate.id == moved.id { return project.visibleGate(moved) }
        var linked = gate
        linked.cuts = moved.cuts
        return project.visibleGate(linked)
    }
    func moveGate(_ moved: Gate) {
        guard busy == nil, gateNaming == nil,
              let index = project.activeGates.firstIndex(where: { $0.id == moved.id }),
              project.activeGates[index].parent == project.focus, moved != project.activeGates[index] else { return }
        var next = project
        next.beginLocalGateEdit()
        if let group = moved.quadrantGroup {
            for j in next.activeGates.indices where next.activeGates[j].quadrantGroup == group {
                next.activeGates[j].cuts = moved.cuts
            }
        } else { next.activeGates[index] = moved }
        pendingMove = moved
        renderDocument(next,edit:true,onError:{ error in
            self.pendingMove = nil
            self.failure = error.localizedDescription
        }) {
            self.note = self.scopeNote
        }
    }
    func pickTool(_ next: Tool) {
        if deferChoice(.tool, { $0.pickTool(next) }) {return}
        guard !project.isHistogram, tool != next, busy == nil else { return }
        clearDraft(); planeTool = next
    }
    func shortcut(_ event: NSEvent) -> Bool {
        guard frame != nil, busy == nil, failure == nil, gateNaming == nil, !showingExcel else { return false }
        let editor = event.window?.firstResponder as? NSTextView
        let mods = event.modifierFlags.intersection([.command,.control,.option,.shift])
        if editor == nil, mods == [.command], panel == .clusters, !editingExploration,
           let link = population, link.id == project.cluster?.id {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "a":
                if !event.isARepeat {refreshPopulation{$0.selectGroups(Set(link.counts.indices))}}
                return true
            case "c":
                if !event.isARepeat {copyHeatmapRequest = UUID()}
                return true
            default: break
            }
        }
        if editor == nil && (panel == .statistics || panel == .layout) {
            if (mods == [.control] || mods == [.control,.shift]) && event.keyCode == 48 {
                cyclePage(mods.contains(.shift) ? -1 : 1); return true
            }
            if mods == [.command,.shift] && [33,30].contains(event.keyCode) {
                cyclePage(event.keyCode == 33 ? -1 : 1); return true
            }
            if (mods.isEmpty && event.keyCode == 120) || (mods == [.command] && event.keyCode == 15) {
                renameRequest = UUID(); return true
            }
        }
        guard panel == .gating else { return false }
        if editor == nil && mods == [.command] && event.keyCode == 37 {
            if !event.isARepeat { pin(project.selected) }
            return true
        }
        guard mods.intersection([.command,.control,.option]).isEmpty else {return false}
        if event.keyCode == 53 && (draft != nil || !polygon.isEmpty) && editor?.hasMarkedText() != true {
            clearDraft(); return true
        }
        guard editor == nil else { return false }
        if event.keyCode == 123 || event.keyCode == 124 {
            stepTube(event.keyCode == 123 ? -1 : 1); return true
        }
        let key = event.charactersIgnoringModifiers?.uppercased() ?? ""
        if let next = Tool.allCases.first(where:{ $0.key == key }) { pickTool(next); return true }
        if tool == .quadrant, let i = Int(key), (0...4).contains(i) { selectRegion(i); return true }
        if [51,117].contains(event.keyCode) {
            if event.isARepeat {return true}
            if !polygon.isEmpty {polygon.removeLast(); return true}
            if draft != nil {clearDraft(); return true}
            let name = selectedOutline ?? project.focus
            guard name != "All" else {return false}
            delete(name); return true
        }
        if event.keyCode == 53 && selectedOutline != nil {selectedOutline = nil; return true}
        if event.keyCode == 126 || event.keyCode == 125 {
            let ids = project.orderedTree().map(\.0)
            if let i = ids.firstIndex(of:project.focus) {
                let next = i + (event.keyCode == 126 ? -1 : 1)
                if ids.indices.contains(next) {choose(focus:ids[next])}
            }
            return true
        }
        if event.keyCode == 36 || event.keyCode == 76 {
            if !polygon.isEmpty { finishPolygon(); return true }
        }
        return false
    }
    private func makeParent(_ doc: Project, previous: ParentPreview?, drawnOn: Frame?, token: Int) throws -> ParentPreview? {
        guard let gate = doc.activeGates.first(where:{ $0.id == doc.focus }), gate.kind != "membership" else { return nil }
        let source = doc.plane(for:gate.parent,definedBy:gate)
        if let previous, previous.gate == gate, previous.source == source { return previous }
        // A newly drawn child has the current view as its exact parent.
        let parent = try drawnOn ?? bridge.render(source, token, selectedOnly:true)
        return ParentPreview(source:source, gate:gate, axes:parent.axes, count:parent.count,
                             image:source.isHistogram ? nil : raster.image(parent, density:source.density, thumbnail:true, pointSize:source.dotSize),
                             histogram:source.isHistogram ? parent.histogram : nil)
    }
    func showParent() {
        if deferChoice(.parent, { $0.showParent() }) {return}
        guard let id = parentPreview?.gate.id else {return}
        reviewGate(id)
    }
    func reviewGate(_ id:String) {
        if deferChoice(.focus, { $0.reviewGate(id) }) {return}
        guard let gate = project.activeGates.first(where:{$0.id == id}), project.hasPopulation(id) else {return}
        if gate.kind == "membership" {
            openFigure(project.gateFigure(id,definedBy:gate))
            return
        }
        var source = project
        source.rememberPlot()
        source = source.plane(for:gate.parent,definedBy:gate)
        if source == project {selectedOutline = id}
        else {load(source) {self.selectedOutline = id}}
    }
    func load(_ doc: Project, edit: Bool = false, done: @escaping () -> Void = {}) {
        renderDocument(doc, edit:edit, onError:nil, done:done)
    }
    private struct EmptySelection: Error {}
    private func renderDocument(_ doc: Project, edit: Bool = false, recordUndo: Bool = true, creating: GateNaming? = nil,
                                opening: Bool = false, cache: ReopenCache? = nil,
                                onError: ((Error) -> Void)?, done: @escaping () -> Void) {
        let cached = parentPreview, previousDoc = project, previousFrame = frame
        let prioritize = !opening && previousFrame != nil && doc.paths.count > 1 && doc.samePanelInputs(previousDoc)
        let drawnOn = creating?.added.count == 1 ? frame : nil
        let status = creating == nil ? tr("Loading samples","正在读取与计算") : tr("Counting events","正在统计事件")
        job(status,interactive:frame != nil && doc.paths == previousDoc.paths,onError:onError) { token in
            // A single-quadrant tool still offers all four choices in the
            // naming sheet. Count them together, then reuse the chosen mask.
            var quadrantCounts = [Int]()
            if let creating, creating.quadrants, creating.initialRegion != 0 {
                var all = previousDoc
                all.appendGates(creating.gates(creating.suggested(0),region:0))
                let group = try self.bridge.render(all, token, selectedOnly:prioritize)
                quadrantCounts = group.samples[doc.selected].stats.suffix(4).map(\.count)
            }
            var f = try cache?.reopen(doc,bridge:self.bridge,token:token)
                ?? self.bridge.render(doc, token, selectedOnly:prioritize)
            if creating?.quadrants == true && quadrantCounts.isEmpty {
                quadrantCounts = f.samples[doc.selected].stats.suffix(4).map(\.count)
            }
            if drawnOn != nil && creating?.quadrants != true && f.count == 0 { throw EmptySelection() }
            let calculated = f.applying(to:doc)
            // The interactive engine may not own masks already counted by the
            // background worker. Preserve verified rows across view changes.
            if prioritize, let previousFrame, previousFrame.samples.count == f.samples.count {
                for i in f.samples.indices where f.samples[i].pending == true &&
                    previousFrame.samples[i].pending != true && previousFrame.samples[i].sha == f.samples[i].sha &&
                    previousDoc.gatesFor(i) == calculated.gatesFor(i) {
                    f.samples[i] = previousFrame.samples[i]
                }
            }
            let finishImage = doc.isHistogram ? nil : self.raster.beginImage(f,density:doc.density,pointSize:doc.dotSize)
            let parent = try self.makeParent(calculated,previous:cached,drawnOn:drawnOn,token:token)
            var projection:GateProjection?, problem:String?
            if let id = calculated.gateMapID {
                if let figure = calculated.projectionFigure(id,gate:calculated.focus),
                   let index = calculated.embeddings?.firstIndex(where:{$0.id == id}) {
                    do {
                        if let fit = calculated.embeddings?[index], fit.current(calculated) {
                            projection = try GateProjection.render(calculated,figure:figure,run:fit,bridge:self.bridge,token:token)
                        } else { problem = self.tr("Historical UMAP","历史 UMAP，分析条件已变") }
                    } catch {
                        guard token == self.bridge.ticket() else {throw CancellationError()}
                        problem = error.localizedDescription
                    }
                } else {problem = self.tr("No UMAP for this tube","本管没有对应的 UMAP 坐标")}
            }
            let bitmap = finishImage?()
            return (f, calculated, parent, bitmap, doc.isHistogram ? "CPU" : self.raster.backend, projection,problem,quadrantCounts)
        } apply: { f, calculated, parent, bitmap, backend,projection,problem,quadrantCounts in
            if let creating, creating.quadrants {
                creating.counts = quadrantCounts
                guard quadrantCounts.count == 4, creating.count(creating.submission?.region ?? creating.initialRegion) > 0 else {
                    onError?(EmptySelection())
                    return
                }
            }
            self.gateProjection = projection; self.projectionError = problem
            if self.mapOpen || self.panel == .clusters { self.closeMap() }
            self.layouts = [:]; self.layoutIssues = [:]
            if edit && recordUndo {
                self.history = Array((self.history + [self.project]).suffix(32))
            }
            if creating == nil { self.gateNaming = nil }
            self.clearDraft()
            let next = calculated
            if opening || (self.hasToolDrafts && !next.sameGateInputs(previousDoc)) {
                self.toolContext = UUID()
                self.hasToolDrafts = !opening && self.panel.isTool
                if opening { self.lastAnalysis = .umap; self.comparingGroups = false }
            }
            if self.project.residual != next.residual || self.project.tubeModes != next.tubeModes || self.project.paths.first != next.paths.first {
                self.matrixDraft = nil
                self.resetMaps()
                if !self.training { self.cancelTraining() }
            }
            if opening {self.resetMCPProject?()}
            self.project = next
            self.parentPreview = parent
            self.frame = f; self.image = bitmap; self.backend = backend
            self.viewport = UUID()
            if f.hasPendingSamples && (previousFrame?.hasPendingSamples != true ||
                !self.calculations.contains(.gates) || !next.sameGateInputs(previousDoc)) {
                self.refreshOtherTubes()
            }
            done()
            guard self.busy == nil, self.gateNaming == nil else { return }
            if self.panel == .layout { self.refreshLayout() }
        }
    }
    func applyCleaning(_ sha:String,filter:AcquisitionFilter) {
        guard busy == nil,!importing,filter.valid,project.fingerprints.contains(sha) else {return}
        var d = project
        var saved = d.exclusions ?? [:]
        saved[sha] = filter.intervals.isEmpty ? nil : filter
        d.exclusions = saved.isEmpty ? nil : saved
        guard project.exclusions != d.exclusions else {return}
        d.schema = max(6,d.schema)
        load(d,edit:true) {
            self.note = self.tr("Gate counts updated. Saved results kept.","已更新门计数，已有分析结果保持不变")
        }
    }
    func setHistogramMode(_ mode:HistogramMode) {
        project.histogramMode = mode == .count ? nil : mode
        if mode != .count {project.schema = max(project.schema,6)}
    }
    func setFullRange(_ full: Bool) {
        if deferChoice(.range, { $0.setFullRange(full) }) {return}
        var doc = project
        doc.fitGate = nil
        doc.fullRange = full ? true : nil
        doc.ranges?[doc.x] = nil
        if !doc.isHistogram { doc.ranges?[doc.y] = nil }
        if doc.ranges?.isEmpty == true { doc.ranges = nil }
        if doc != project { load(doc,edit:true) }
    }
    func setGateFit(_ enabled: Bool) {
        if deferChoice(.range, { $0.setGateFit(enabled) }) {return}
        var doc = project
        doc.fitGate = enabled ? true : nil
        if doc != project { load(doc,edit:true) }
    }
    func applyMatrix(_ matrix: Adjustment) {
        guard !importing, busy == nil else { return }
        var doc = project
        doc.residual = matrix.identity ? nil : matrix
        guard doc.residual != project.residual else { return }
        if doc.residual != nil { doc.schema = max(doc.schema,3) }
        if doc.embeddings?.isEmpty == false { doc.schema = max(7,doc.schema) }
        load(doc,edit:true) {
            self.note = self.tr("Updated gates in all tubes","已重算全部样本的门")
        }
    }
    func undo() {
        guard !importing, busy == nil else { return }
        if var previous = history.last {
            if previous.paths == project.paths {
                previous.sampleGroups = project.sampleGroups
                previous.sampleGroupColors = project.sampleGroupColors
                previous.sampleGroupOrder = project.sampleGroupOrder
                previous.comparisonOrder = project.comparisonOrder
                previous.board = project.board
                previous.keepLayouts(from:project)
                previous.keepResults(from:project)
            }
            load(previous) { _ = self.history.popLast() }
        }
    }
    func choose(sample: Int? = nil, focus: String? = nil) {
        if deferChoice(sample == nil ? .focus : .sample, { $0.choose(sample:sample,focus:focus) }) {return}
        var d = project
        let index = sample ?? d.selected
        guard d.paths.indices.contains(index) else {return}
        if let focus, !d.hasPopulation(focus,in:index) {return}
        guard index != d.selected || (focus ?? d.focus) != d.focus else {return}
        d.selectPopulation(sample:sample,focus:focus)
        load(d)
    }
    func stepTube(_ offset: Int) {
        let ids = tubeOrder
        guard canNavigate, let i = ids.firstIndex(of:project.selected), ids.indices.contains(i + offset) else { return }
        choose(sample:ids[i + offset])
    }
    func setAxis(_ isX: Bool, _ name: String) {
        if deferChoice(isX ? .x : .y, { $0.setAxis(isX,name) }) {return}
        var d = project
        if d.gateMapID != nil {d.gateAxes = GateAxes(gate:d.focus,embedding:nil);d.isHistogram = false}
        if !isX { d.isHistogram = false }
        if isX { if d.y == name { d.y = d.x }; d.x = name }
        else { if d.x == name { d.x = d.y }; d.y = name }
        if d != project { load(d) }
    }
    func configureAxes(_ names: [String], _ scales: [String], _ limits: [[Double]?]) {
        if deferChoice(.axes, { $0.configureAxes(names,scales,limits) }) {return}
        var doc = project
        if limits.contains(where: { $0 != nil }) { doc.fitGate = nil }
        var ranges = doc.ranges ?? [:]
        for i in names.indices {
            if doc.fitGate == true && doc.scales[names[i]] == scales[i] { continue }
            doc.scales[names[i]] = scales[i]
            ranges[names[i]] = limits[i]
        }
        doc.ranges = ranges.isEmpty ? nil : ranges
        if doc != project { load(doc,edit:true) }
    }
    func setScale(_ axis: String, _ value: String) {
        configureAxis(axis,scale:value,limits:nil)
    }
    func configureAxis(_ axis: String, scale: String, limits: [Double]?) {
        configureAxes([axis],[scale],[limits])
    }
    func resizePlot(zoom: Double, dots: Double) {
        if deferChoice(.zoom, { $0.resizePlot(zoom:zoom,dots:dots) }) {return}
        guard let frame, busy == nil else { return }
        var d = project
        d.plotScale = zoom == 1 ? nil : zoom
        d.pointSize = dots == 1 ? nil : dots
        if d.isHistogram || dots == project.dotSize { project = d; return }
        let updated = d
        job(tr("Updating view","切换显示"),interactive:true) { _ in
            (self.raster.image(frame,density:updated.density,pointSize:updated.dotSize),self.raster.backend)
        } apply: { bitmap,backend in
            self.image = bitmap; self.backend = backend; self.project = updated
        }
    }
    func setDensity(_ density: Bool) {
        if deferChoice(.style, { $0.setDensity(density) }) {return}
        if mapOpen && busy == nil { closeMap() }
        if project.gateMapID != nil {
            var doc = project
            doc.gateAxes = GateAxes(gate:doc.focus,embedding:nil)
            doc.density = density; doc.isHistogram = false
            load(doc);return
        }
        guard let frame, density != project.density || project.isHistogram else { return }
        let size = project.dotSize
        job(self.tr("Updating view","切换显示"),interactive:true) { _ in
            (self.raster.image(frame, density:density,pointSize:size), self.raster.backend)
        } apply: { bitmap, backend in
            if self.project.isHistogram {
                self.clearDraft(); self.viewport = UUID()
                self.project.isHistogram = false
            }
            self.image = bitmap; self.backend = backend; self.project.density = density
        }
    }
    func showHistogram() {
        if deferChoice(.style, { $0.showHistogram() }) {return}
        if mapOpen && busy == nil { closeMap() }
        if project.gateMapID != nil {
            var doc = project
            doc.gateAxes = GateAxes(gate:doc.focus,embedding:nil)
            doc.isHistogram = true
            load(doc);return
        }
        guard frame != nil, busy == nil, !project.isHistogram else { return }
        clearDraft()
        viewport = UUID()
        project.isHistogram = true
        image = nil; backend = "CPU"
    }
    func selectRegion(_ value: Int) {
        guard busy == nil, gateNaming == nil, (0...4).contains(value), region != value else {return}
        region = value
        if let draft, draft.kind == "quadrant" { completeGate(draft) }
    }
    func completeGate(_ gate: Gate) {
        guard let frame, busy == nil, gateNaming == nil, gate.parent == project.focus else { return }
        draft = gate; polygon = []
        let doc = project
        var rule = gate
        rule.freezeAxes(doc.scales)
        let request = GateNaming(rule,counts:[],region:region,frame:frame,project:doc,language:language)
        // Present once, before any work on the serialized analysis queue.
        gateNaming = request
        let failed: (Error) -> Void = { error in
            if self.gateNaming === request { self.gateNaming = nil }
            if error is EmptySelection {
                self.note = self.tr("No events in selection","选区内没有事件")
                return // Keep the editable outline and the previous tree.
            }
            self.clearDraft()
            self.failure = error.localizedDescription
        }
        var next = doc
        next.appendGates(request.added)
        renderDocument(next,edit:true,creating:request,onError:failed) {
            if !request.quadrants, let child = self.frame { request.counts = [child.count] }
            self.note = self.scopeNote
            if let submission = request.submission {
                self.applyGateName(request,name:submission.name,region:submission.region)
            }
        }
    }
    func finishPolygon() {
        guard polygon.count >= 3, let f = frame else { return }
        let vertices = polygon.map { [f.axes[0].value($0.x), f.axes[1].value(1-$0.y)] }
        completeGate(Gate(id:"Preview", parent:project.focus, kind:"polygon", x:project.x, y:project.y, vertices:vertices))
    }
    func keepGateName(_ request: GateNaming) {
        guard gateNaming === request else { return }
        gateNaming = nil
        resumeChoices()
    }
    func finishNaming(_ request: GateNaming, name: String, region: Int) {
        guard gateNaming === request, request.available(name,region:region),
              request.pending || request.count(region) > 0 else { return }
        if busy != nil {
            request.submission = (name,region)
            gateNaming = nil
            return
        }
        gateNaming = nil
        applyGateName(request,name:name,region:region)
        resumeChoices()
    }
    private func applyGateName(_ request: GateNaming, name: String, region: Int) {
        let added = request.added
        guard project.activeGates.suffix(added.count).elementsEqual(added) else {return}
        let updated = request.gates(name,region:region)
        guard updated != added else {return}
        // Amend the creation so one Undo removes the gate, including its chosen name.
        var next = project
        next.activeGates.removeLast(added.count)
        for gate in added {next.activePlots.drawings[gate.id] = nil}
        next.focus = added[0].parent
        if next.isHistogram { next.activeHistograms?.remove(added[0].id) }
        next.appendGates(updated)
        // A leaf rename never changes a completed analysis.
        if region == request.initialRegion,
           next.gateMapID == nil, project.gateMapID == nil, var current = frame {
            let ids = Dictionary(uniqueKeysWithValues:zip(added.map(\.id),updated.map(\.id)))
            for i in current.samples.indices where next.gatesFor(i) != project.gatesFor(i) {
                for j in current.samples[i].stats.indices {
                    if let id = ids[current.samples[i].stats[j].gate_id] {
                        current.samples[i].stats[j].gate_id = id
                    }
                }
            }
            if var parent = parentPreview {
                parent.source.gatePlots = next.gatePlots
                parent.source.activeGates = next.activeGates
                parent.source.activeHistograms = next.activeHistograms
                if parent.gate == added.first { parent.gate = updated[0] }
                parentPreview = parent
            }
            project = next
            frame = current
            viewport = UUID()
            layouts = [:]; layoutIssues = [:]
            if current.hasPendingSamples { refreshOtherTubes() }
            note = scopeNote
            return
        }
        renderDocument(next,edit:true,recordUndo:false,onError:nil) { self.note = self.scopeNote }
    }
    var scopeNote: String {
        let count = project.paths.count - (project.tubeGates?.count ?? 0)
        return project.independent || project.gates.isEmpty || count <= 1 ? tr("This tube only","仅当前管") :
            tr(count == 1 ? "1 shared tube" : "\(count) shared tubes","\(count) 管共享")
    }
    func toggleStrategy(for index: Int? = nil) {
        var doc = project
        if let index {
            guard doc.paths.indices.contains(index) else {return}
            doc.selectPopulation(sample:index)
        }
        doc.rememberPlot()
        let rejoining = doc.independent
        doc.isolate(!rejoining)
        if rejoining {doc.restorePlot()}
        load(doc,edit:true) { self.note = self.scopeNote }
    }
    func confirmShareTree() {
        guard !importing, busy == nil, let sample else {return}
        let total = project.paths.count, overrides = project.tubeGates?.count ?? 0
        guard overrides > 0 else {
            note = tr("All tubes already share these gates","所有样本已共用这套门"); return
        }
        let others = overrides - (project.independent ? 1 : 0)
        let alert = NSAlert()
        alert.messageText = tr("Apply gates from \(sample.label) to all \(total) tubes?",
                               "将「\(sample.label)」的门应用到全部 \(total) 管？")
        alert.informativeText = tr("Apply the entire tree (\(project.activeGates.count) gates). Future edits affect only the tube you edit.",
                                   "应用当前整套门树（\(project.activeGates.count) 个门）。之后调整门时只改变当前管。")
        if others > 0 {
            alert.informativeText += tr("\n\(others) other tubes have separate gates. Applying to all replaces them.",
                                        "\n另有 \(others) 管使用独立门树，应用到全部会覆盖这些调整。")
        }
        alert.addButton(withTitle:tr("Cancel","取消"))
        alert.addButton(withTitle:others > 0 ? tr("Replace all","覆盖全部") : tr("Apply to all","应用到全部"))
        if others > 0 && project.independent { alert.addButton(withTitle:tr("Keep separate gates","保留其他独立管")) }
        switch alert.runModal() {
        case .alertSecondButtonReturn: shareTree()
        case .alertThirdButtonReturn: shareTree(keepingOverrides:true)
        default: break
        }
    }
    func shareTree(keepingOverrides:Bool = false) {
        guard !importing, busy == nil else {return}
        var doc = project
        doc.shareActiveTree(keepingOverrides:keepingOverrides)
        if doc != project {load(doc,edit:true) { self.note = self.scopeNote }}
    }
    func delete(_ id: String) {
        guard busy == nil, id != "All", project.activeGates.contains(where:{$0.id == id}) else {return}
        let alert = NSAlert()
        alert.messageText = self.tr("Delete \(id) and its descendants?","删除「\(id)」及其子门？")
        alert.informativeText = tr("This tube only · \(project.orderedTree(id).count) gate(s)","仅当前管 · 删除 \(project.orderedTree(id).count) 个门")
        alert.addButton(withTitle:self.tr("Cancel","取消")); alert.addButton(withTitle:self.tr("Delete","删除"))
        guard let window = workbenchWindow ?? NSApp.keyWindow ?? NSApp.mainWindow, window.attachedSheet == nil else {return}
        let source = project.selected, gates = project.activeGates
        alert.beginSheetModal(for:window) { result in
            guard result == .alertSecondButtonReturn, self.project.selected == source,
                  self.project.activeGates == gates else {return}
            self.removeBranch(id)
        }
    }
    func removeBranch(_ id: String) {
        var d = project
        guard d.activeGates.contains(where:{$0.id == id}) else {return}
        d.beginLocalGateEdit()
        d.deleteBranch(id)
        if d != project { load(d,edit:true) }
    }
    func discardOK() -> Bool {
        guard dirty else { return true }
        let alert = NSAlert()
        alert.messageText = self.tr("Save changes to this project?","保存当前项目的更改？")
        alert.informativeText = self.tr("The project saves sample settings and committed gates. An unfinished selection will be lost.","已保存的门和样本设置会写入项目。尚未保存为子门的选区不会写入。")
        alert.addButton(withTitle:self.tr("Save","保存")); alert.addButton(withTitle:self.tr("Cancel","取消")); alert.addButton(withTitle:self.tr("Don’t Save","不保存"))
        switch alert.runModal() {
        case .alertFirstButtonReturn: return save()
        case .alertThirdButtonReturn: return true
        default: return false
        }
    }
    func newProject() {
        guard !importing, busy == nil, discardOK() else { return }
        resetMCPProject?()
        closeMap()
        lastAnalysis = .umap
        hasToolDrafts = false
        comparingGroups = false
        boardWindow?.orderOut(nil); layouts = [:]; layoutIssues = [:]
        calculations.reset(); cancelTraining(); resetMaps(); bridge.cancel(); frame = nil; image = nil; parentPreview = nil; project = Project()
        gateProjection = nil; projectionError = nil
        matrixDraft = nil; lastSaved = project; savedURL = nil; history = []; gateNaming = nil; clearDraft(); note = ""; exportURL = nil
        warmUp()
    }
    func importPanel() {
        guard !importing, busy == nil else { return }
        let panel = NSOpenPanel()
        panel.title = self.tr("Choose FCS files from the same panel","选择同面板 FCS 文件"); panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [UTType(filenameExtension:"fcs")!]
        if panel.runModal() == .OK { add(panel.urls) }
    }
    final class ImportBatch {
        let urls: [URL], initial: Project, toBoard: Bool
        var next = 0
        var rejected: [String] = []
        init(_ urls: [URL], _ initial: Project, _ toBoard: Bool) {
            self.urls = urls; self.initial = initial; self.toBoard = toBoard
        }
    }
    func add(_ urls: [URL], knownMode: String? = nil) {
        guard !importing, busy == nil, !urls.isEmpty else { return }
        let task = ImportBatch(urls, project, panel == .board)
        batch = task
        if ![.board,.gating].contains(panel) { navigate(.gating) }
        if project.paths.isEmpty { firstTube(task,mode:knownMode ?? Project().mode) }
        else { advance(task) }
    }
    private func firstTube(_ task: ImportBatch, mode: String) {
        guard batch === task else { return }
        guard task.next < task.urls.count else { finishImport(task); return }
        let url = task.urls[task.next]
        var doc = Project()
        doc.mode = mode; doc.paths = [url.path]
        #if UITEST
        let started = DispatchTime.now().uptimeNanoseconds
        #endif
        renderDocument(doc,onError:{ error in
            task.rejected.append(url.lastPathComponent + " · " + self.message(error.localizedDescription))
            task.next += 1
            self.firstTube(task,mode:mode)
        }) {
            #if UITEST
            self.firstTubeMS = Double(DispatchTime.now().uptimeNanoseconds-started)/1e6
            #endif
            task.next += 1
            if task.toBoard && self.boardWindow?.isVisible != true { self.panel = .board }
            self.advance(task)
        }
    }

    // Read up to two tubes ahead. A failed pair retries individually. Only merge new
    // metadata on the main thread; never replace a view or an in-flight edit.
    private func advance(_ task: ImportBatch, single:Bool = false) {
        guard batch === task else { return }
        if task.next >= task.urls.count { finishImport(task); return }
        guard busy == nil else {
            DispatchQueue.main.asyncAfter(deadline:.now()+0.04) { self.advance(task,single:single) }
            return
        }
        let urls = Array(task.urls.dropFirst(task.next).prefix(single ? 1 : 2))
        let base = project, token = bridge.ticket()
        var doc = base
        doc.paths.append(contentsOf:urls.map(\.path))
        let request = doc
        bridge.queue.async {
            let result = Result { try self.bridge.extendPanel(request,token) }
            DispatchQueue.main.async { self.merge(result,urls,base,task) }
        }
    }
    private func merge(_ result: Result<Bridge.Appended,Error>, _ urls: [URL], _ base: Project, _ task: ImportBatch) {
        guard batch === task else { return }
        guard busy == nil else {
            DispatchQueue.main.asyncAfter(deadline:.now()+0.04) { self.merge(result,urls,base,task) }
            return
        }
        guard project.gates == base.gates, project.residual == base.residual else {
            advance(task); return
        }
        switch result {
        case .failure(let error):
            if urls.count > 1 { advance(task,single:true); return }
            task.rejected.append(urls[0].lastPathComponent + " · " + message(error.localizedDescription))
        case .success(let added):
            // Keep the current plane fixed during streaming or an active edit.
            if let f = frame, project.fitGate != true, project.fullRange != true {
                for (i,name) in [project.x,project.y].enumerated() where project.ranges?[name] == nil {
                    if base.selected != project.selected || base.scales[name] != project.scales[name] ||
                       base.ranges?[name] != nil || base.fullRange == true || base.fitGate == true ||
                       (name != base.x && name != base.y) ||
                       (added.tubeRanges?.contains(name) == true) != (f.axes[i].tubeRange == true) ||
                       added.autoLimits[name].map({ $0 != [f.axes[i].minimum,f.axes[i].maximum] }) == true {
                        frame?.needsAxisRefresh = true
                    }
                }
            }
            for (url,sample) in zip(urls,added.samples) {
                let index = project.paths.count
                func extend(_ doc: inout Project) {
                    doc.paths.append(url.path); doc.fingerprints.append(sample.sha)
                }
                // An edit made while loading must not undo the remainder of the import.
                for i in history.indices where history[i].paths == project.paths &&
                    history[i].paths.count > task.initial.paths.count { extend(&history[i]) }
                if index == task.initial.paths.count {
                    history = Array((history + [project]).suffix(32))
                }
                extend(&project)
                frame?.samples.append(sample)
            }
        }
        task.next += urls.count
        objectWillChange.send()
        advance(task)
    }
    func stopImport() {
        guard let task = batch else { return }
        if busy != nil { cancel() }
        finishImport(task)
    }
    private func finishImport(_ task: ImportBatch) {
        batch = nil
        let n = project.paths.count-task.initial.paths.count
        let skipped = frame?.samples.dropFirst(task.initial.paths.count).filter {
            $0.automatic == "invalid" && project.mode == "auto"
        }.count ?? 0
        var message = tr("Imported \(n) of \(task.urls.count) tubes","已导入 \(n) / \(task.urls.count) 管")
        if skipped > 0 {
            message += tr(" · Invalid matrix skipped in \(skipped) tubes"," · \(skipped) 管矩阵异常，未应用补偿")
        }
        if let added = frame?.samples.dropFirst(task.initial.paths.count) {
            if added.contains(where: { $0.automatic == "unscaled" }) {
                message += tr(" · Missing $PnE. Check channel values before analysis.",
                              " · 部分通道缺少 $PnE，保留通道原值，请核对放大方式")
            }
            if project.mode == "auto" && added.contains(where: { $0.automatic == "legacy" }) {
                message += tr(" · Legacy compensation skipped. Check file values.",
                              " · 未自动应用旧版补偿，请核对文件读数")
            }
        }
        note = message
        refreshImportedAxes()
        if !task.rejected.isEmpty { failure = task.rejected.joined(separator:"\n") }
    }
    // Finish processing mouse-up and any gate it creates before changing the plane.
    private func scheduleAxisRefresh() {
        guard frame?.needsAxisRefresh == true, !importing else {return}
        DispatchQueue.main.async { [weak self] in self?.refreshImportedAxes() }
    }
    private func refreshImportedAxes() {
        guard frame?.needsAxisRefresh == true, !importing, busy == nil,
              !draggingPlot, gateNaming == nil, draft == nil, polygon.isEmpty,
              pendingMove == nil, !mapOpen, gateProjection == nil else {return}
        let message = note
        load(project) { self.note = message }
    }
    func open(_ input: URL? = nil) {
        guard !managingStorage, !importing, busy == nil else { return }
        var url = input
        if url == nil {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [UTType(filenameExtension:"cytorhytm")!,UTType(filenameExtension:"wsp")!]
            if panel.runModal() == .OK { url = panel.url }
        }
        guard let url else {return}
        if url.pathExtension.lowercased() == "wsp" {
            importWorkspace(url); return
        }
        guard discardOK() else {return}
        loadSavedProject(url)
    }

    private func loadSavedProject(_ url: URL, recovery: URL? = nil, allowIncomplete: Bool = false) {
        job(tr("Checking saved results","正在校验已保存的结果"),onError:{ error in
            guard error is ResultStore.Unavailable else {
                self.failure = error.localizedDescription
                return
            }
            let alert = NSAlert()
            alert.messageText = self.tr("Some saved results are missing or damaged","部分本地分析结果缺失或损坏")
            alert.informativeText = self.tr(
                "Choose the Results folder from a project package to restore them. Opening a copy skips unavailable runs, missing membership gates and their descendants. The original project stays unchanged.",
                "可从迁移包的 Results 文件夹恢复。若打开副本，将跳过无法恢复的分析、缺失成员数据的门及其子门，保留原项目。")
            alert.addButton(withTitle:self.tr("Locate Results…","定位结果文件夹…"))
            alert.addButton(withTitle:self.tr("Cancel","取消"))
            alert.addButton(withTitle:self.tr("Open a Copy","打开可用内容副本"))
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                let picker = NSOpenPanel()
                picker.canChooseDirectories = true; picker.canChooseFiles = false
                picker.message = self.tr("Select the Results folder in the package.","请选择迁移包内的 Results 文件夹。")
                if picker.runModal() == .OK, let folder = picker.url {
                    self.loadSavedProject(url,recovery:folder)
                }
            case .alertThirdButtonReturn: self.loadSavedProject(url,recovery:recovery,allowIncomplete:true)
            default: break
            }
        }) { _ in
            try Project.loadProject(url,recovery:recovery,allowIncomplete:allowIncomplete)
        } apply: { opened in
            var doc = opened.project
            let missing = doc.paths.indices.filter { !FileManager.default.fileExists(atPath:doc.paths[$0]) }
            if !missing.isEmpty {
                let picker = NSOpenPanel()
                picker.canChooseDirectories = true; picker.canChooseFiles = false
                picker.message = self.tr("Locate missing original FCS files. File names and fingerprints must match.",
                                         "请选择缺失的原始 FCS 所在文件夹，应用将核对文件名和指纹。")
                guard picker.runModal() == .OK, let folder = picker.url else { return }
                for i in missing {
                    doc.paths[i] = folder.appendingPathComponent(URL(fileURLWithPath:doc.paths[i]).lastPathComponent).path
                }
            }
            let copy = opened.portable || opened.incomplete || !missing.isEmpty
            let d = doc
            self.calculations.reset(); self.cancelTraining(); self.resetMaps()
            self.renderDocument(d,opening:true,cache:ReopenCache(url,workspace:self.gateStore),onError:nil) {
                self.matrixDraft = nil
                self.panel = .gating
                self.savedURL = copy ? nil : url
                self.lastSaved = copy ? Project() : self.project
                self.history = []
                if opened.incomplete {
                    self.note = self.tr("Incomplete copy. Save as a new project.","已跳过缺失的结果，请另存副本")
                } else if copy {
                    self.note = self.tr("Sources verified. Save a local copy.","原始文件已校验，请保存本地副本")
                } else {
                    self.note = self.tr("Source files verified","已校验 \(d.paths.count) 份原始文件")
                }
            }
        }
    }

    func packageProject() {
        guard !importing, busy == nil, frame != nil else { return }
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true; picker.canChooseFiles = false; picker.canCreateDirectories = true
        picker.prompt = tr("Package Here","打包到此处")
        picker.message = tr("Create a folder containing the project and its analysis results. Transfer the original FCS files separately.",
                            "新建文件夹，包含当前项目和分析结果。迁移时请另行复制原始 FCS 文件。")
        guard picker.runModal() == .OK, let parent = picker.url else { return }
        let doc = project, name = savedURL?.deletingPathExtension().lastPathComponent ?? "CytoRhytm"
        calculate(.export(UUID()),tr("Packaging project and results","正在打包项目和分析结果")) { _,_ in
            try doc.package(in:parent,name:name)
        } apply: { folder in
            self.exportURL = folder
            self.note = self.tr("Packaged project and results without FCS","已打包项目和分析结果，不含原始 FCS")
        }
    }

    private(set) var savingProject = false
    @discardableResult func save(asNew: Bool = false, inBackground: Bool = false) -> Bool {
        guard !managingStorage, !importing, frame != nil, busy == nil else { return false }
        var url = asNew ? nil : savedURL
        if url == nil {
            let panel = NSSavePanel()
            panel.allowedContentTypes = [UTType(filenameExtension:"cytorhytm")!]
            panel.nameFieldStringValue = self.tr("Analysis.cytorhytm","流式分析.cytorhytm")
            panel.message = self.tr("UMAP and clustering data stay on this Mac. To transfer them, use Package Project and Results. Keep the original FCS files.",
                                    "UMAP 和聚类数据长期保存在本机。跨电脑迁移请使用“打包项目和分析结果”，并保留原始 FCS。")
            guard panel.runModal() == .OK else { return false }
            url = panel.url
        }
        guard let url else { return false }
        let doc = project
        func didSave() {
            self.savingProject = false
            self.savedURL = url; self.lastSaved = doc
            self.cacheSavedProject()
            self.note = self.tr("Project saved","项目已保存"); self.exportURL = nil
        }
        if inBackground {
            savingProject = true
            job(tr("Saving project and local results","正在保存项目和本地结果"),onError:{ error in
                self.savingProject = false
                self.failure = error.localizedDescription
            }) { _ in
                try doc.save(url)
            } apply: { didSave() }
            return true
        }
        // The close confirmation must wait for an atomic save before quitting.
        do {
            try doc.save(url)
            didSave()
            return true
        } catch { failure = error.localizedDescription; return false }
    }
    private func cacheSavedProject(writePlot: Bool = true) {
        guard let url = savedURL, let frame,
              let cache = ReopenCache(url,workspace:gateStore) else { return }
        let doc = lastSaved
        bridge.queue.async { cache.store(doc,frame:frame,writePlot:writePlot) }
    }
    func exportGates() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.prompt = self.tr("Export Here","导出到此处"); panel.message = self.tr("A new folder will contain statistics, event membership, channels and analysis settings for all samples.","将创建新文件夹，包含全部样本的门统计、逐事件清单、通道及分析参数。")
        guard panel.runModal() == .OK, let root = panel.url else { return }
        let formatter = DateFormatter(); formatter.dateFormat = "yyyyMMdd-HHmmss"
        let url = root.appendingPathComponent("CytoRhytm-" + formatter.string(from:Date()))
        let doc = project
        calculate(.export(UUID()),tr("Exporting all samples","导出全部样本")) { worker, token in try worker.export(doc, to:url, token) } apply: { _ in
            self.exportURL = url; self.note = self.tr("Exported all samples","已导出 \(doc.paths.count) 个样本")
        }
    }
}

extension Workspace {
    func closeMap() {
        mapRequest = UUID()
        populationRequest = UUID()
        linked = nil; population = nil; editingExploration = false; copyExploration = false; panel = .gating
        pendingPopulation = nil
        trainingIssue = nil
    }
    func openMap() {
        guard frame != nil, busy == nil else { return }
        panel = .umap
        if let last = project.embeddingIndex { displayMap(last) }
    }
    private func makeMap(_ doc: Project, _ run: Embedding, _ index: Int, _ filter: MapFilter,
                         _ previous: LinkedMap?, _ token: Int, groups:Set<Int>? = nil, worker:Bridge? = nil,
                         reuseRows:Bool = true, reuseLabels:Bool = true, population:PopulationLink? = nil) throws -> LinkedMap {
        let bridge = worker ?? self.bridge
        var sourceDoc = run.source(doc,highlight:filter.gate)
        sourceDoc.x = filter.x; sourceDoc.y = filter.y
        sourceDoc.focus = filter.gate ?? "All"
        sourceDoc.selected = run.options.indices[0]
        let rows: LinkedRows
        if reuseRows, let previous, previous.filter.x == filter.x, previous.filter.y == filter.y,
           previous.filter.channel == filter.channel, previous.filter.gate == filter.gate {
            rows = previous.rows
        } else { rows = try bridge.link(sourceDoc,run.keys,filter.channel,token) }
        let normalized: [SIMD2<Float>]
        if let previous, previous.filter.extent == filter.extent { normalized = previous.normalized }
        else if let population, population.filter.extent == filter.extent, !population.normalized.isEmpty {
            normalized = population.normalized
        }
        else { normalized = try LinkedMap.normalize(run,extent:filter.extent) }
        let labels = (reuseLabels ? previous?.clusterIDs : nil) ?? population?.mapGroups
        let clusters = labels ?? LinkedMap.match(run,doc.cluster?.result.assignments)
        return try LinkedMap.render(index:index,run:run,filter:filter,rows:rows,clusters:clusters,normalized:normalized,groups:groups,
                                    sampleGroups:doc.groupNames,colors:doc.groupPalette)
    }
    func fitMap(_ options: FitOptions) {
        let doc = project
        let index = doc.embeddings?.count ?? 0
        let filter = MapFilter(x:doc.x,y:doc.y,zoomed:true,framing:.automatic)
        train("UMAP") { worker, token in
            let run = try worker.fit(doc,options,token,progress:self.analysisProgress("UMAP",token,worker:worker))
            let map = try self.makeMap(doc,run,index,filter,nil,token,worker:worker)
            return (run,map)
        } apply: { result, present in
            let (run,map) = result
            guard run.current(self.project) else { self.staleTraining(); return }
            self.project.embeddings = (self.project.embeddings ?? []) + [run]
            if present {
                self.mapRequest = UUID()
                self.project.selectedEmbedding = run.id
                self.panel = .umap; self.editingExploration = false; self.population = nil
                self.showMap(map,run)
            } else if self.mapOpen && self.linked == nil && self.project.embeddingIndex == index {
                // The user may have returned to UMAP after navigating during a fit.
                self.displayMap(index)
            }
            self.note = self.tr("UMAP added to project","UMAP 已加入项目")
        }
    }
    func removeEmbedding(_ id:UUID) {
        guard busy == nil, !importing, !training, mapOpen,
              project.embeddings?.contains(where:{$0.id == id}) == true else {return}
        var next = project
        for key in project.dependentFigures(id) {layouts[key] = nil; layoutIssues[key] = nil}
        next.removeEmbedding(id)
        // Undo restores gate history only. Do not retain removed coordinates
        // in its snapshots or let an older snapshot resurrect this result.
        for i in history.indices {history[i].removeEmbedding(id)}
        linked = nil; population = nil; pendingMap = nil; pendingPopulation = nil
        mapFilters[id] = nil; mapCache.removeAll(); populationCache.removeAll()
        mapRequest = UUID(); populationRequest = UUID()
        gateProjection = nil; projectionError = nil
        if var preview = parentPreview {
            preview.source.removeEmbedding(id)
            parentPreview = preview
        }
        project = next
        viewport = UUID()
        if let index = next.embeddingIndex {displayMap(index)}
        note = tr("UMAP removed from project","已从项目移除 UMAP")
    }
    // A new fit gets its own ID. Selections, gates and pinned figures stay
    // attached to the exact event keys and coordinates on which they were drawn.
    func recomputeMap(_ id:UUID) {
        guard let old = project.embeddings?.first(where:{$0.id == id}),
              old.options.indices.allSatisfy({project.hasPopulation(old.options.parent,in:$0)}) else {return}
        fitMap(old.options)
    }
    func presentMarkerMap(_ index:Int,filter:MapFilter) {
        guard busy == nil, !importing else {return}
        if panel == .clusters {closeMap()}
        panel = .umap
        editingExploration = false
        displayMap(index,filter:filter)
    }
    func displayMap(_ index: Int, filter: MapFilter? = nil, cluster:UUID? = nil) {
        guard let runs = project.embeddings, runs.indices.contains(index) else { return }
        let initialCluster = project.cluster?.id
        var target = project
        if let cluster {target.selectedCluster = cluster}
        let doc = target, run = runs[index]
        mapRequest = UUID()
        let request = mapRequest
        let names = doc.groupNames
        var next = filter ?? mapFilters[run.id] ?? MapFilter(x:doc.x,y:doc.y,zoomed:true,framing:.automatic)
        if let group = next.group, !run.options.indices.contains(where:{names[$0] == group}) {next.group = nil}
        if next.color == MapFilter.byGroup && !run.options.indices.contains(where:{!names[$0].isEmpty}) {next.color = ""}
        if let gate = next.gate {
            let source = run.source(doc,highlight:gate)
            if !run.options.indices.allSatisfy({source.hasPopulation(gate,in:$0)}) {next.gate = nil}
        }
        if next.color == MapFilter.byCluster && doc.cluster == nil {next.color = ""}
        if case .groups(let groups) = next.emphasis {
            let valid = groups.intersection(run.options.indices.map{names[$0]})
            next.emphasis = valid.isEmpty ? nil : .groups(valid)
        }
        if case .clusters = next.emphasis, let cluster, cluster != initialCluster {next.emphasis = nil}
        let key = LinkInputs(doc,run,next)
        let cached = mapCache.filter{$0.view.index == index && $0.key.run == run}
        if let previous = cached.first(where:{$0.key == key && $0.view.filter == next && $0.view.sampleGroups == names && $0.view.groupPalette == doc.groupPalette})?.view {
            if let cluster {project.selectedCluster = cluster}
            if project.selectedEmbedding != run.id {project.selectedEmbedding = run.id}
            showMap(previous,run)
            return
        }
        let match = cached.first { entry in
            let f = entry.view.filter
            return entry.key.sameRows(as:key) && f.x == next.x && f.y == next.y &&
                f.channel == next.channel && f.gate == next.gate
        }
        let previous = match ?? cached.first(where:{$0.key == key}) ?? cached.first
        let reuseLabels = previous?.key == key
        let linkedPopulation = populationCache.first {
            $0.revision == viewport && $0.view.id == doc.cluster?.id && $0.matches(run) && !$0.view.normalized.isEmpty
        }?.view
        // Keep the current image and selection together until the replacement is
        // ready. A refit under the same ID must never use the prior row keys.
        if linked?.index == index && cached.isEmpty {linked = nil}
        let revision = viewport, origin = panel
        let status = match == nil ? tr("Linking events","正在回查事件") : tr("Updating plot","正在更新图形")
        pendingMap = (request,index,next)
        calculate(.map,status) { worker,token in
            try self.makeMap(doc,run,index,next,previous?.view,token,worker:worker,
                             reuseRows:match != nil,reuseLabels:reuseLabels,population:linkedPopulation)
        } apply: { view in
            guard self.mapRequest == request, self.panel == origin, self.viewport == revision,
                  self.project.selectedEmbedding == doc.selectedEmbedding, self.project.embeddings?.firstIndex(of:run) == index,
                  self.project.sampleGroups == doc.sampleGroups, self.project.sampleGroupColors == doc.sampleGroupColors, self.project.cluster?.id == initialCluster else {return}
            if let cluster {self.project.selectedCluster = cluster}
            self.project.selectedEmbedding = run.id
            self.showMap(view,run)
        }
    }
    func assignSampleGroup(_ name:String, to indices:Set<Int>) {
        guard busy == nil, !importing else {return}
        var doc = project
        doc.setGroup(name,for:indices)
        guard doc.sampleGroups != project.sampleGroups else {return}
        var palette = project.groupPalette
        let clean = name.trimmingCharacters(in:.whitespacesAndNewlines)
        if palette[clean] == nil {palette[clean] = project.nextGroupColor}
        palette[""] = nil
        doc.sampleGroupColors = palette
        applySampleGroups(doc)
    }
    func setGroupColor(_ color:UInt32?, for name:String) {
        let key = name.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !key.isEmpty, !importing, busy == nil,
              color != nil || !project.groupNames.contains(key) else {return}
        var palette = project.groupPalette
        guard palette[key] != color else {return}
        palette[""] = nil
        palette[key] = color
        var doc = project
        doc.sampleGroupColors = palette.isEmpty ? nil : palette
        if color == nil {
            doc.sampleGroupOrder?.removeAll{$0 == key}
            doc.comparisonOrder?.removeAll{$0 == key}
        }
        applySampleGroups(doc)
    }
    @discardableResult func moveGroup(_ group:String, to target:String) -> Bool {
        guard busy == nil, !importing, group != target else {return false}
        var order = project.orderedGroups
        guard let from = order.firstIndex(of:group), let to = order.firstIndex(of:target) else {return false}
        order.insert(order.remove(at:from),at:to)
        project.sampleGroupOrder = order
        return true
    }
    @discardableResult func renameSampleGroup(_ old:String,to new:String) -> Bool {
        var next = project
        let clean = new.trimmingCharacters(in:.whitespacesAndNewlines)
        guard busy == nil, !importing, next.renameGroup(old,to:clean) else {return false}
        mapFilters = mapFilters.mapValues { value in
            var filter = value
            filter.replaceGroup(old,with:clean)
            return filter
        }
        mapCache.removeAll()
        populationCache.removeAll()
        applySampleGroups(next,rename:(old,clean))
        return true
    }
    func applySampleGroups(_ updated:Project,rename:(String,String)? = nil) {
        var doc = updated
        var pages = doc.pages, changed = false
        for p in pages.indices {
            for f in pages[p].figures.indices {
                let figure = pages[p].figures[f]
                guard var map = figure.map, map.filter.color == MapFilter.byGroup || map.filter.group != nil,
                      let run = doc.embeddings?.first(where:{$0.id == map.run}) else {continue}
                layouts[figure.id] = nil; layoutIssues[figure.id] = nil
                if map.filter.color != MapFilter.byCluster {
                    map.legendSlots = doc.legendSlots(run,map.filter)
                    pages[p].figures[f].map = map
                    changed = true
                }
            }
        }
        if changed {doc.setPages(pages,active:doc.currentLayout.id)}
        project = doc
        if mapOpen,let index = doc.embeddingIndex {displayMap(index)}
        if panel == .clusters, doc.cluster != nil {
            refreshPopulation { f in
                if let rename, f.sampleGroup == rename.0 {f.sampleGroup = rename.1}
            }
        }
        if panel == .layout {refreshLayout()}
    }
    func filterMap(_ update: (inout MapFilter) -> Void) {
        guard let map = linked else { return }
        // A second click can arrive while the first highlight is still painting.
        var base = map.filter
        if let pendingMap, pendingMap.request == mapRequest, pendingMap.index == map.index,
           calculations.contains(.map) {base = pendingMap.filter}
        var filter = base
        update(&filter)
        if filter.group != base.group || filter.tube != base.tube {filter.emphasis = nil}
        if filter != base {displayMap(map.index,filter:filter)}
    }
    func selectMap(_ rect: CGRect?, original: Bool = false) {
        guard let map = linked, let run = project.embeddings?[map.index] else { return }
        mapRequest = UUID()
        let request = mapRequest, doc = project
        let revision = viewport, origin = panel
        calculate(.map,tr("Selecting events","正在圈选事件")) { worker,token in
            var next = run, filter = map.filter
            next.selection = rect.map { map.brush($0,original:original,run:run) }
            filter.gate = nil
            let view = try self.makeMap(doc,next,map.index,filter,map,token,worker:worker)
            return (next,view)
        } apply: { result,view in
            guard self.mapRequest == request, self.panel == origin, self.viewport == revision, self.project.selectedEmbedding == run.id,
                  self.project.embeddings?.firstIndex(of:run) == map.index else {return}
            self.project.embeddings?[map.index] = result
            for item in self.project.pages.flatMap(\.figures) where item.map?.run == result.id &&
                item.map?.filter.gate == nil && item.map?.groups == nil {
                self.layouts[item.id] = nil
            }
            self.showMap(view,result)
        }
    }
}

extension Workspace {
    func navigate(_ target: Panel) {
        if deferChoice(.panel, { $0.navigate(target) }) {return}
        guard busy == nil, target != panel, !importing || [.board,.gating].contains(target) else { return }
        note = ""; exportURL = nil
        if mapOpen || panel == .clusters { closeMap() }
        if target == .umap { openMap(); return }
        panel = target
        if target == .clusters { refreshPopulation() }
        if target == .layout { refreshLayout() }
    }

    func refreshOtherTubes() {
        guard let rows = frame?.samples else {return}
        let pending = rows.indices.filter { rows[$0].pending == true }
        guard !pending.isEmpty else {return}
        let snapshot = project
        pendingGateWork?.cancel()
        let work = Progress(totalUnitCount:Int64(pending.count))
        pendingGateWork = work
        let interactive = bridge, generation = bridge.ticket()
        let title = tr("Other tubes","其他管门统计")
        calculate(.gates,"\(title)  0 / \(pending.count)") { worker,token in
            // Reuse the verified live panel. A second process reading the entire
            // batch can evict the very data needed for the next foreground edit.
            var results = rows
            // Yield the queue after each small batch. Start with one tube so a
            // sample switch can run immediately, then adapt to the cost of the tree.
            var offset = 0, width = 1
            while offset < pending.count {
                let end = min(offset + width, pending.count)
                let indices = Array(pending[offset..<end])
                let started = DispatchTime.now().uptimeNanoseconds
                let batch: [Sample]? = try interactive.queue.sync {
                    guard !work.isCancelled, worker.ticket() == token,
                          interactive.ticket() == generation else { return nil }
                    return try interactive.gateSummaries(snapshot,indices:indices,token:generation)
                }
                guard let batch else { return results }
                for (index,row) in zip(indices,batch) { results[index] = row }
                offset = end
                let elapsed = DispatchTime.now().uptimeNanoseconds - started
                if elapsed < 150_000_000 { width = min(4,width*2) }
                if elapsed > 350_000_000 { width = max(1,width/2) }
                DispatchQueue.main.async {
                    guard !work.isCancelled, worker.ticket() == token else {return}
                    self.calculations.update(.gates,"\(title)  \(end) / \(pending.count)")
                }
            }
            return results
        } apply: { rows in
            guard !work.isCancelled, interactive.ticket() == generation,
                  self.project.sameGateInputs(snapshot), var current = self.frame,
                  current.hasPendingSamples, current.samples.count == rows.count else {return}
            // Never replace the current plot, selection, draft or naming field.
            for i in rows.indices where i != self.project.selected && current.samples[i].pending == true {
                current.samples[i] = rows[i]
            }
            self.frame = current
            // A save may have completed while other tubes were still being counted.
            if self.lastSaved.sameGateInputs(snapshot) { self.cacheSavedProject(writePlot:false) }
        }
    }
    func selectCycle(_ index:Int) {
        guard busy == nil, project.cycleResults.indices.contains(index) else {return}
        project.selectedCycle = index
    }
    func setComparison(_ settings:GroupComparisonSettings, table:UUID) {
        guard busy == nil, let i = project.tables?.firstIndex(where:{$0.id == table}) else {return}
        project.tables?[i].comparison = settings
    }
    func setBiologicalIDs(_ edits:[String:String]) {
        guard busy == nil, !importing else {return}
        var ids = project.biologicalIDs ?? [:]
        for sha in project.fingerprints {
            guard let value = edits[sha]?.trimmingCharacters(in:.whitespacesAndNewlines) else {continue}
            ids[sha] = value.isEmpty ? nil : value
        }
        project.biologicalIDs = ids.isEmpty ? nil : ids
    }
    func selectTable(_ id: UUID) {
        guard busy == nil, project.tables?.contains(where:{$0.id == id}) == true else { return }
        project.selectedTable = id
    }
    func newTable(_ options: AnalysisOptions, result:AnalysisResult? = nil, select:Bool = true) {
        let existing = project.tables ?? []
        var n = existing.count+1
        while existing.contains(where:{$0.name == tr("Table \(n)","统计表 \(n)")}) { n += 1 }
        let item = StatTable(name:tr("Table \(n)","统计表 \(n)"),options:options,result:result)
        project.tables = existing + [item]
        if select { project.selectedTable = item.id }
        project.schema = max(project.schema,options.additionalReferences == nil ? 3 : 6)
    }
    func renameTable(_ name: String) {
        guard let i = project.tables?.firstIndex(where:{$0.id == project.currentTable?.id}) else { return }
        let text = String(name.trimmingCharacters(in:.whitespacesAndNewlines).prefix(80))
        guard !text.isEmpty else {return}
        project.tables?[i].name = text
    }
    func deleteTable() {
        guard let table = project.currentTable else {return}
        let alert = NSAlert()
        alert.messageText = tr("Delete “\(table.name)”?","删除「\(table.name)」？")
        alert.informativeText = tr("Samples and gates are kept.","保留样本与门。")
        alert.addButton(withTitle:tr("Cancel","取消")); alert.addButton(withTitle:tr("Delete","删除"))
        guard alert.runModal() == .alertSecondButtonReturn else {return}
        removeTable(table.id)
    }
    func removeTable(_ id:UUID) {
        let active = project.currentTable?.id == id
        project.tables?.removeAll{$0.id == id}
        if active {project.selectedTable = project.tables?.first?.id}
    }
    func analyze(_ options: AnalysisOptions) {
        if options.kind == .clusters { runExplore(options,nil); return }
        if options.kind == .statistics && project.currentTable == nil { newTable(options) }
        runReport(options,tableID:options.kind == .statistics ? project.currentTable?.id : nil)
    }
    private func runReport(_ options:AnalysisOptions,tableID:UUID?) {
        let doc = project
        let key = tableID.map(BackgroundCalculations.Key.table) ?? .cycle
        calculate(key,tr("Analyzing events","正在分析事件")) { worker,token in
            try worker.analyze(doc,options,token)
        } apply: { report in
            guard self.project.matchesAnalysis(doc,options) else { self.staleTraining(); return }
            var result = report.result
            if let frame = self.frame {
                var labels = [Int:[String]]()
                for i in options.indices where frame.samples.indices.contains(i) {
                    labels[i] = frame.samples[i].compensated ?? []
                }
                result.compensatedChannels = labels
            }
            let report = Report(options:report.options,result:result)
            if let id = tableID {
                guard let i = self.project.tables?.firstIndex(where:{$0.id == id}) else {return}
                if self.project.tables?[i].result != nil {
                    // Publish only on success, without stealing a newer selection.
                    self.newTable(report.options,result:report.result,select:self.project.currentTable?.id == id)
                } else {
                    self.project.tables?[i].options = report.options
                    self.project.tables?[i].result = report.result
                    self.project.tables?[i].waiting = nil
                    self.project.schema = max(self.project.schema,options.additionalReferences == nil ? 3 : 6)
                }
            } else {
                let runs = self.project.cycleResults + [report]
                self.project.reports?[Panel.cycle.rawValue] = nil
                self.project.cycleRuns = runs
                if self.project.selectedCycle == doc.selectedCycle {
                    self.project.selectedCycle = runs.count - 1
                }
                self.project.schema = max(7,self.project.schema)
            }
            self.note = self.tr("Results added to project","结果已加入项目")
        }
    }

    func cyclePage(_ offset: Int) {
        let isLayout = panel == .layout
        let ids = isLayout ? project.pages.map(\.id) : (project.tables ?? []).map(\.id)
        guard let i = ids.firstIndex(where:{ $0 == (isLayout ? project.currentLayout.id : project.currentTable?.id) }) else {return}
        let next = ids[(i + offset + ids.count) % ids.count]
        if isLayout { selectLayout(next) } else { selectTable(next) }
    }
    func layoutName(_ page: LayoutPage) -> String {
        page.name.isEmpty ? tr("Layout 1","排图 1") : page.name
    }
    func selectLayout(_ id: UUID) {
        guard busy == nil, project.currentLayout.id != id,
              project.pages.contains(where:{$0.id == id}) else {return}
        project.selectedLayout = id; refreshLayout()
    }
    func newLayout() {
        guard busy == nil else { return }
        let existing = project.pages.map(layoutName)
        var n = existing.count+1
        while existing.contains(tr("Layout \(n)","排图 \(n)")) { n += 1 }
        project.currentLayout = LayoutPage(name:tr("Layout \(n)","排图 \(n)"))
    }
    func renameLayout(_ name:String) {
        let text = String(name.trimmingCharacters(in:.whitespacesAndNewlines).prefix(80))
        if !text.isEmpty { project.currentLayout.name = text }
    }
    func deleteLayout() {
        let page = project.currentLayout
        let alert = NSAlert()
        alert.messageText = tr("Delete “\(layoutName(page))”?","删除「\(layoutName(page))」？")
        alert.informativeText = tr("Only this page will be removed. Original plots and gates are kept.","仅移除此页，保留原图与门。")
        alert.addButton(withTitle:tr("Cancel","取消")); alert.addButton(withTitle:tr("Delete","删除"))
        if alert.runModal() == .alertSecondButtonReturn { removeLayout() }
    }
    func removeLayout() {
        let page = project.currentLayout
        var pages = project.pages
        guard let index = pages.firstIndex(where:{$0.id == page.id}) else {return}
        pages.remove(at:index)
        if pages.isEmpty {pages = [LayoutPage(name:"")]}
        project.setPages(pages,active:pages[min(index,pages.count-1)].id)
        for item in page.figures { layouts[item.id] = nil }
        refreshLayout()
    }
    func pin(_ index: Int) {
        guard project.fingerprints.indices.contains(index) else { return }
        if panel == .gating,index == project.selected,let projection = gateProjection {
            pinFigure(projection.figure)
        } else { pinFigure(Figure(project,index)) }
    }
    func pinMap(_ index:Int) {
        guard let runs = project.embeddings,runs.indices.contains(index) else {return}
        pinFigure(mapFigure(runs[index],filter:MapFilter(x:project.x,y:project.y)))
    }
    func pinFigure(_ source:Figure, before:UUID? = nil, at point:CGPoint? = nil) {
        guard busy == nil, source.map != nil || source.layerSources(project) != nil else { return }
        var figure = source
        figure.id = UUID()
        var page = project.currentLayout
        let pos = page.figures.firstIndex(where:{$0.id == before}) ?? page.figures.count
        page.figures.insert(figure,at:pos)
        if page.isFree {page.placeNew(figure,at:point)}
        project.currentLayout = page
        note = tr("Added to ","已加入") + layoutName(page)
        if panel == .layout { refreshLayout() }
    }
    func updateFigure(_ figure:Figure) {
        guard busy == nil, let i = project.currentLayout.figures.firstIndex(where:{$0.id == figure.id}) else {return}
        let old = project.currentLayout.figures[i]
        project.currentLayout.figures[i] = figure
        if old.viewKey != figure.viewKey {
            layouts[figure.id] = nil
            refreshLayout()
        }
    }
    func applyStyleToPage(_ style:FigureStyle?) {
        guard busy == nil else {return}
        for i in project.currentLayout.figures.indices {
            project.currentLayout.figures[i].style = style
        }
    }
    func layoutColumns(_ n:Int) { project.currentLayout.columns = min(8,max(1,n)) }
    func layoutGap(_ gap:Double,horizontal:Bool) {
        if horizontal {project.currentLayout.horizontalGap = gap}
        else {project.currentLayout.verticalGap = gap}
    }
    func layoutTextScale(_ scale:Double) {
        let clamped = min(2.0,max(0.7,(scale*20).rounded()/20))
        project.currentLayout.textScale = abs(clamped - 1.0) < 0.001 ? nil : clamped
    }
    func layoutFree(_ free:Bool,reset:Bool = false) {
        var page = project.currentLayout
        page.freeform = free
        if free {page.preparePositions(reset:reset)}
        project.currentLayout = page
    }
    func layoutPosition(_ id:UUID,_ position:FigurePosition) {
        guard position.valid else {return}
        project.currentLayout.positions?[id.uuidString] = position
    }
    func unpin(_ id: UUID) {
        project.currentLayout.figures.removeAll { $0.id == id }
        project.currentLayout.positions?[id.uuidString] = nil
        layouts[id] = nil
    }
    func moveFigure(_ id:UUID, before:UUID?) {
        var figures = project.currentLayout.figures
        guard id != before, let i = figures.firstIndex(where:{$0.id == id}) else {return}
        let item = figures.remove(at:i)
        figures.insert(item,at:figures.firstIndex(where:{$0.id == before}) ?? figures.count)
        project.currentLayout.figures = figures
    }
    func openFigure(_ figure: Figure) {
        if let map = figure.map {
            guard let index = project.embeddings?.firstIndex(where:{$0.id == map.run}) else {
                note = tr("UMAP source unavailable.","找不到原始 UMAP 分析。"); return
            }
            if map.gateOnly == true,let tube = map.filter.tube,let gate = map.filter.gate {
                guard map.exists(in:project) else {note = tr("Missing gate","找不到来源门");return}
                var doc = project
                doc.selectPopulation(sample:tube,focus:gate)
                doc.gateAxes = GateAxes(gate:gate,embedding:map.run)
                load(doc) {self.panel = .gating}
                return
            }
            if let cluster = map.cluster {project.selectedCluster = cluster}
            if let groups = map.groups {
                panel = .clusters
                refreshPopulation(map:map.run) {
                    $0.tube = map.filter.tube; $0.sampleGroup = map.filter.group
                    $0.bySampleGroup = map.filter.color == MapFilter.byGroup
                    $0.extent = map.filter.extent; $0.selectGroups(groups)
                }
            } else {
                panel = .umap
                displayMap(index,filter:map.filter)
            }
            return
        }
        if figure.overlay != nil {overlayDraft = figure; return}
        var doc = project
        doc.rememberPlot()
        guard var source = figure.source(doc) else {return}
        if source.gateMapID != nil {source.gateAxes = GateAxes(gate:source.focus,embedding:nil)}
        load(source,edit:source.scales != project.scales) { self.panel = .gating }
    }
    func makeTile(_ doc: Project, _ token: Int, large: Bool, worker:Bridge? = nil) throws -> BoardTile {
        let f = try (worker ?? bridge).render(doc,token,selectedOnly:worker == nil)
        let renderer = worker === calculations.worker ? calculations.raster : raster
        return renderer.beginTile(f,doc,large:large)()
    }
    func refreshLayout() {
        let doc = project
        let pending = doc.currentLayout.figures.filter { item in
            guard layouts[item.id] == nil else {return false}
            if let map = item.map {return map.exists(in:doc)}
            return item.layerSources(doc) != nil
        }
        guard !pending.isEmpty else {return}
        let status = tr("Updating layout","更新排图")
        let view = viewport
        calculate(.layout,status) { worker, token in
            var result = [UUID:BoardTile](), errors = [UUID:String]()
            // Keep one draw in flight while fetching the next plane. Overlays
            // still use their common-axis pass before rendering any layers.
            var drawing:(id:UUID,finish:()->BoardTile)?
            for item in pending {
                if let map = item.map,let index = doc.embeddings?.firstIndex(where:{$0.id == map.run}),
                   let fit = doc.embeddings?[index] {
                    guard map.gateOnly != true || fit.current(doc) else {
                        errors[item.id] = self.tr("Historical UMAP · inputs changed","历史 UMAP · 分析条件已变")
                        continue
                    }
                    do {
                        if map.gateOnly == true {
                            result[item.id] = try GateProjection.render(doc,figure:item,run:fit,bridge:worker,token:token).tile
                            continue
                        }
                        var source = doc
                        source.selectedCluster = map.cluster
                        let view = try self.makeMap(source,fit,index,map.filter,nil,token,groups:map.groups,worker:worker)
                        result[item.id] = BoardTile(map:view,groups:map.groups)
                    } catch {
                        guard worker.ticket() == token else {throw CancellationError()}
                        errors[item.id] = error.localizedDescription
                    }
                } else if let docs = item.layerSources(doc) {
                    if docs.count == 1, var source = docs.first {
                        if source.fitGate == true {source.ranges = nil}
                        let frame = try worker.render(source,token,selectedOnly:false)
                        let finish = self.calculations.raster.beginTile(frame,source,large:true)
                        if let drawing {result[drawing.id] = drawing.finish()}
                        drawing = (item.id,finish)
                    } else {
                        result[item.id] = try self.overlayTile(docs,token:token,large:true,worker:worker)
                    }
                }
            }
            if let drawing {result[drawing.id] = drawing.finish()}
            return (result,errors)
        } apply: { result,errors in
            guard self.viewport == view, self.project.sampleGroups == doc.sampleGroups, self.project.sampleGroupColors == doc.sampleGroupColors else {return}
            for item in pending where self.project.currentLayout.figures.contains(item) {
                if let id = item.map?.run,
                   self.project.embeddings?.first(where:{$0.id == id}) != doc.embeddings?.first(where:{$0.id == id}) {continue}
                self.layouts[item.id] = result[item.id]
                self.layoutIssues[item.id] = errors[item.id].map(self.message)
            }
        }
    }
}

// WSP files are import-only. A new project must always get a different URL.
extension Workspace {
    func pickWorkspace() {
        guard !importing, busy == nil else {return}
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [UTType(filenameExtension:"wsp")!]
        if picker.runModal() == .OK, let url = picker.url {importWorkspace(url)}
    }
    private func review(_ lines:[String]) -> NSAlert {
        let alert = NSAlert()
        let scroll = NSScrollView(frame:NSRect(x:0,y:0,width:510,height:218))
        scroll.hasVerticalScroller = true
        let text = NSTextView(frame:scroll.contentView.bounds)
        text.font = NSFont.systemFont(ofSize:12)
        text.isEditable = false; text.isSelectable = true
        text.isVerticallyResizable = true; text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.string = lines.joined(separator:"\n")
        scroll.documentView = text
        alert.accessoryView = scroll
        return alert
    }
    func showImportReview() {
        guard let name = project.wspSource, let lines = project.wspReview else {return}
        let alert = review(lines)
        alert.messageText = name
        alert.informativeText = tr("Comparison at import time","导入时的核对记录")
        alert.addButton(withTitle:tr("OK","好"))
        alert.runModal()
    }
    func importWorkspace(_ url: URL, folder: URL? = nil) {
        guard !importing, busy == nil else {return}
        calculate(.workspace,tr("Reading FlowJo workspace","读取 FlowJo 工作区")) { worker,token in
            try worker.readWorkspace(url,folder:folder,token:token) { update in
                DispatchQueue.main.async {
                    guard worker.ticket() == token else { return }
                    let stage: String
                    switch update.stage {
                    case .read: stage = self.tr("Matching and reading FCS","匹配并读取 FCS")
                    case .prepare: stage = self.tr("Preparing samples","处理样本数据")
                    case .gates: stage = self.tr("Recomputing gates","重算门控")
                    }
                    self.calculations.update(.workspace,stage + "  \(update.current) / \(update.total)")
                }
            }
        } apply: { result in
            let n = result.document?.paths.count ?? 0
            let k = result.differences.count
            let checked = result.checked
            let summary = self.tr("\(n) matched · \(result.missing.count) unresolved · \(k) of \(checked) gate counts differ",
                                  "匹配 \(n) 管 · 未匹配 \(result.missing.count) 管 · \(checked) 个门中 \(k) 个计数不同")
            var lines = [summary, self.tr("Recomputed from FCS. WSP tables, layouts and saved statistics are not imported.",
                                        "按 FCS 重新计算。未导入 WSP 的统计表、排图和历史统计值。")]
            if let doc = result.document {
                if doc.paths.indices.contains(where: {doc.gatesFor($0).contains(where: {$0.wspGrid != nil})}) {
                    lines.append(self.tr("Imported polygons use the saved gate resolution where supported. New gates use continuous coordinates.",
                                         "支持的多边形门按原文件的圈门分辨率计算。新画的门按连续坐标计算。"))
                }
                if doc.wspTime != nil {
                    lines.append(self.tr("Time uses the workspace version and sample clock. Check gates near the start of acquisition.",
                                         "时间轴按工作区版本和各样本的时间参数换算。请复核紧贴采集起点的门。"))
                }
            }
            if !result.missing.isEmpty {
                lines += ["",self.tr("Missing or ambiguous FCS","未找到或存在同名 FCS")] + result.missing
            }
            if !result.warnings.isEmpty {
                lines += ["",self.tr("Import notes","导入提示")] + result.warnings
            }
            if k > 0 {
                lines += ["",self.tr("Gate counts differ. Verify these branches before use.","以下门计数不同，请核对分支后再使用。")] + result.differences
            }
            if let groups = result.document?.wspGroups {
                lines += ["", self.tr("Groups","分组")] + groups.keys.sorted().map { "\($0) · \(groups[$0]?.count ?? 0)" }
            }
            let alert = self.review(lines)
            alert.messageText = self.tr("Import FlowJo workspace","导入 FlowJo 工作区")
            alert.informativeText = self.tr("Open a new project. The WSP and FCS files stay unchanged.",
                                            "将新建项目，保留原始 WSP 和 FCS。")
            if k > 0 || !result.warnings.isEmpty || !result.missing.isEmpty { alert.alertStyle = .warning }
            alert.addButton(withTitle:self.tr("Cancel","取消"))
            alert.addButton(withTitle:self.tr("Locate FCS…","定位 FCS 文件夹…"))
            if n > 0 {alert.addButton(withTitle:self.tr("Import \(n) matched","导入匹配的 \(n) 管"))}
            let response = alert.runModal()
            if response == .alertSecondButtonReturn {
                let picker = NSOpenPanel()
                picker.canChooseDirectories = true; picker.canChooseFiles = false
                picker.directoryURL = folder ?? url.deletingLastPathComponent()
                picker.message = self.tr("Choose the FCS folder. We also check its immediate subfolders.",
                                         "选择 FCS 目录，同时检查下一级子文件夹。")
                if picker.runModal() == .OK, let root = picker.url {self.importWorkspace(url,folder:root)}
            } else if response == .alertThirdButtonReturn, let doc = result.document, self.discardOK() {
                guard self.busy == nil, !self.importing else {return}
                self.bridge.adoptWorkspaceSession(from:self.calculations.worker)
                self.adoptWorkspace(doc,source:url,review:lines)
            }
        }
    }
    func adoptWorkspace(_ sourceProject:Project, source:URL, review:[String]) {
        calculations.reset(); cancelTraining(); resetMaps()
        var doc = sourceProject
        doc.schema = 4; doc.wspSource = source.lastPathComponent; doc.wspReview = review
        renderDocument(doc,opening:true,onError:nil) {
            self.panel = .gating; self.savedURL = nil; self.lastSaved = Project()
            self.history = []; self.matrixDraft = nil; self.note = review.first ?? ""
        }
    }
}

extension Workspace {
    private func initialFilter(_ doc: Project, _ run:ClusterRun) -> PopulationFilter {
        let names = run.options.features
        return PopulationFilter(x:names.first ?? doc.x,y:names.dropFirst().first ?? doc.y,marker:names.first ?? doc.x)
    }

    func runExplore(_ requested:AnalysisOptions?, _ requestedFit:FitOptions?,
                    reuse:Bool = false, merging:Set<Int>? = nil) {
        let before = project
        let plan = ExplorePlan(before,requested,requestedFit,reuse:reuse && merging == nil)
        let fit = plan.map == .train ? requestedFit : nil
        guard var settings = requested, plan.clusters != .reuse else {
            if let fit {fitMap(fit); return}
            guard plan.map == .reuse || plan.clusters == .reuse else {return}
            editingExploration = false; trainingIssue = nil
            let destination:Panel = plan.clusters == .reuse ? .clusters : .umap
            if panel != destination {navigate(destination)}
            else if mapOpen, let index = project.embeddingIndex {displayMap(index)}
            else {refreshPopulation()}
            note = tr("Using saved results","已沿用保存的分析结果")
            return
        }
        if plan.clusters == .recut {settings.sourceID = before.cluster?.id}
        let options = settings
        let markersOnly = plan.clusters == .markers
        let related = merging != nil || markersOnly || (options.sourceID != nil && options.sourceID == before.cluster?.id)
        let prior = related && population?.id == before.cluster?.id ? population : nil
        let action = merging != nil ? tr("Merge clusters","合并分群") :
            markersOnly ? tr("Update markers","更新表型") : options.method
        let title = action + (fit == nil ? "" : " + UMAP")
        train(title) { worker,token in
            var doc = before
            let method = fit == nil ? options.method : "1/2 · " + options.method
            let report:Report
            let name:String
            if let merging, let source = before.cluster {
                report = try worker.merge(doc,run:source,groups:merging,token:token,
                                          progress:self.analysisProgress(title,token,worker:worker))
                let groups = merging.sorted().map(options.group).joined(separator:"+")
                name = "\(options.method) \((doc.clusterRuns?.count ?? 0)+1) · \(groups) · K \(report.options.k)"
            } else if markersOnly, let source = before.cluster {
                self.analysisProgress(title,token,worker:worker)(AnalysisProgress(stage:"medians"))
                report = try worker.updateMarkers(doc,run:source,markers:options.markers ?? options.features,token:token)
                name = "\(options.method) \((doc.clusterRuns?.count ?? 0)+1) · K \(options.k) · " + self.tr("Markers","表型")
            } else {
                report = try worker.analyze(doc,options,token,upcomingMap:fit,
                                            progress:self.analysisProgress(method,token,worker:worker))
                name = "\(options.method) \((doc.clusterRuns?.count ?? 0)+1) · K \(options.k)"
            }
            let modeName = options.metaMode == .fast ? self.tr("Fast","快速") : self.tr("Standard","标准")
            var run = ClusterRun(report,doc,name:options.isSOM ? name + " · " + modeName : name)
            if related, var heat = before.cluster?.heatmapSettings {
                let names = Set(run.options.markers ?? run.options.features)
                heat.thresholds = heat.thresholds.filter {names.contains($0.key)}
                run.heatmapSettings = heat
            }
            doc.clusterRuns = (doc.clusterRuns ?? []) + [run]
            doc.selectedCluster = run.id; doc.schema = max(5,doc.schema)
            if let fit {
                let map = try worker.fit(doc,fit,token,progress:self.analysisProgress("2/2 · UMAP",token,worker:worker))
                doc.embeddings = (doc.embeddings ?? []) + [map]
                doc.selectedEmbedding = map.id
            }
            var filter = prior?.filter ?? self.initialFilter(doc,run)
            if !markersOnly {filter.selectGroups(merging?.min().map {[$0]} ?? [])}
            let link = try PopulationLink.make(doc,filter:filter,previous:prior,bridge:worker,token:token)
            // For a joint fit the training worker already has the source samples.
            // Share its coordinates and labels instead of starting another worker
            // and reopening every FCS on the first switch to the UMAP tab.
            var view:LinkedMap?
            if fit != nil, let index = doc.embeddingIndex, let map = doc.embeddings?[index] {
                let settings = MapFilter(x:doc.x,y:doc.y,zoomed:true,framing:.automatic)
                view = try? self.makeMap(doc,map,index,settings,nil,token,worker:worker,population:link)
            }
            return (doc,link,view)
        } apply: { result, present in
            let (doc,link,view) = result
            guard let run = doc.cluster, run.current(self.project),
                  fit == nil || doc.embeddings?.last?.current(self.project) == true else {
                self.staleTraining()
                return
            }
            if present {
                self.project = doc; self.showPopulation(link); self.linked = nil
                if let view, let map = doc.embeddings?[view.index] {self.rememberMap(view,map)}
                self.panel = .clusters; self.editingExploration = false
            } else {
                // Append only the new results. Never replace intervening edits,
                // brushes, tables, selection, or the user's current panel.
                self.project.clusterRuns = (self.project.clusterRuns ?? []) + [run]
                self.project.schema = max(5,self.project.schema)
                if fit != nil, let map = doc.embeddings?.last {
                    self.project.embeddings = (self.project.embeddings ?? []) + [map]
                }
                if self.mapOpen, self.linked == nil, let index = self.project.embeddingIndex {
                    self.displayMap(index)
                } else if self.panel == .clusters && self.population == nil {
                    self.refreshPopulation()
                }
            }
            self.note = self.tr("Analysis saved in project","分析结果已加入项目")
        }
    }

    func refreshPopulation(run id:UUID? = nil, map:UUID? = nil, pin:Bool? = nil,
                           change:(inout PopulationFilter)->Void = { _ in }) {
        var next = project
        if let id { next.selectedCluster = id }
        if let map { next.selectedEmbedding = map }
        guard let run = next.cluster else { return }
        populationRequest = UUID()
        let request = populationRequest
        let embedding = next.embeddingIndex.flatMap {next.embeddings?[$0]}
        let saved = populationCache.first { $0.view.id == run.id && $0.revision == viewport }
        let previous = population?.id == run.id ? population : saved?.view
        var filter = previous.map(requestedFilter) ?? initialFilter(next,run)
        change(&filter)
        let names = next.groupNames
        if let group = filter.sampleGroup, !run.options.indices.contains(where:{names[$0] == group}) {
            filter.sampleGroup = nil
        }
        if !run.options.indices.contains(where:{!names[$0].isEmpty}) {filter.bySampleGroup = false}
        if let pin {
            next.clusterReference = pin ? ClusterReference(run:run.id,groups:filter.groups) : nil
            filter.gate = nil
        }
        let doc = next, target = filter
        if let saved, saved.view.filter == target, saved.view.sampleGroups == names, saved.view.groupPalette == doc.groupPalette,
           saved.reference == doc.clusterReference, saved.matches(embedding) {
            pendingPopulation = nil
            project.selectedCluster = doc.selectedCluster
            project.selectedEmbedding = doc.selectedEmbedding
            project.clusterReference = doc.clusterReference
            showPopulation(saved.view)
            return
        }
        pendingPopulation = (run.id,target)
        let revision = viewport, origin = panel
        calculate(.population,tr("Linking populations","正在回查群体")) { worker,token in
            if var link = previous, id == nil, map == nil, pin == nil,
               link.sampleGroups == names, link.groupPalette == doc.groupPalette, link.filter.extent != target.extent {
                var prior = target
                prior.extent = link.filter.extent
                if link.filter == prior {
                    try link.reframe(target.extent)
                    return link
                }
            }
            return try PopulationLink.make(doc,filter:target,previous:previous,bridge:worker,token:token)
        } apply: { result in
            guard self.populationRequest == request, self.panel == origin, self.viewport == revision,
                  self.project.sampleGroups == doc.sampleGroups, self.project.sampleGroupColors == doc.sampleGroupColors,
                  self.project.clusterRuns?.contains(where:{$0.id == run.id}) == true else {return}
            self.pendingPopulation = nil
            self.project.selectedCluster = doc.selectedCluster
            self.project.selectedEmbedding = doc.selectedEmbedding
            self.project.clusterReference = doc.clusterReference
            self.showPopulation(result)
        }
    }

    func selectClustering(_ id:UUID) {
        guard mapOpen else {refreshPopulation(run:id); return}
        guard let map = linked else {return}
        displayMap(map.index,filter:map.filter,cluster:id)
    }

    func mergeClusters() {
        guard let run = project.cluster, run.current(project), let link = population,
              link.id == run.id, link.filter.groups.count > 1, !calculations.contains(.population) else {return}
        runExplore(run.options,nil,merging:link.filter.groups)
    }

    func recut(_ k:Int) {
        guard let run = project.cluster, run.current(project), run.options.isSOM else {return}
        var opts = run.options
        opts.k = k; opts.sourceID = run.id; opts.stability = false; opts.mergedGroups = nil
        runExplore(opts,nil)
    }

    func validPopulationName(_ name:String,indices:[Int]) -> Bool {
        GateName.valid(name) &&
        indices.allSatisfy {i in !project.gatesFor(i).contains{GateName.key($0.id) == GateName.key(name)} }
    }
    func addMembership(_ source:Gate,to indices:[Int],preferred:Int?,recluster:Bool = false) {
        guard busy == nil,!indices.isEmpty,validPopulationName(source.id,indices:indices) else {return}
        var doc = project,gate = source
        doc.rememberPlot()
        doc.gateAxes = nil
        gate.freezeAxes(doc.scales)
        if indices.contains(where:{doc.strategy($0) == nil}) {doc.gates.append(gate)}
        for i in indices where doc.strategy(i) != nil {doc.tubeGates?[doc.fingerprints[i]]?.gates.append(gate)}
        doc.selected = preferred.flatMap {indices.contains($0) ? $0 : nil} ?? (indices.contains(doc.selected) ? doc.selected : indices[0])
        doc.focus = gate.id;doc.schema = max(gate.embeddingID == nil ? 5 : 6,doc.schema)
        load(doc,edit:true) {
            if recluster { self.panel = .clusters; self.editingExploration = true }
            self.note = self.tr("Created child gate in \(indices.count) tubes","已在 \(indices.count) 管创建子门") + " · " + self.gateLabel(gate.parent) + " › " + gate.id
        }
    }
    func savePopulation(_ text:String,recluster:Bool,only:Int? = nil) {
        let name = text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard let run = project.cluster, let link = population, link.id == run.id, let frame else {return}
        let names = project.groupNames
        let indices = run.options.indices.filter{ i in
            (only == nil || i == only) && (link.filter.sampleGroup == nil || names[i] == link.filter.sampleGroup)
        }
        guard run.result.rows.contains(where:{row in indices.contains(row.index) && link.filter.groups.contains{(row.sizes?[$0] ?? 0)>0}}) else {
            failure = tr("Choose at least one nonempty group.","请至少选择一个有事件的群体。")
            return
        }
        guard validPopulationName(name,indices:indices)
        else { failure = tr("Use a unique name up to 48 characters.","请使用不重复的门名，最多 48 个字符。"); return }
        do {
            var gate = try run.membership(name,groups:link.filter.groups,doc:project,frame:frame)
            let included = Set(indices.map{project.fingerprints[$0]})
            gate.members = gate.members?.filter{included.contains($0.key)}
            if link.embedding != nil,let index = project.embeddingIndex {
                gate.embeddingID = project.embeddings?[index].id
            }
            addMembership(gate,to:indices,preferred:only ?? link.filter.tube,recluster:recluster)
        } catch {failure = error.localizedDescription}
    }
}

extension Workspace {
    func setHeatmap(_ settings:HeatmapSettings, for id:UUID) {
        guard busy == nil, let run = project.cluster, run.id == id,
              settings.valid(for:run.options), let i = project.clusterRuns?.firstIndex(where:{$0.id == id}) else {return}
        project.clusterRuns?[i].heatmapSettings = settings == HeatmapSettings() ? nil : settings
    }
    func annotateGroup(_ id:UUID, _ index:Int, _ text:String) {
        guard project.cluster?.id == id else {return}
        _ = annotateGroups(id,[index:text])
    }
    func annotateGroups(_ id:UUID, _ labels:[Int:String]) -> Bool {
        var next = project
        guard !importing, busy == nil, let a = next.clusterRuns?.firstIndex(where:{$0.id == id}),
              var run = next.clusterRuns?[a], !labels.isEmpty else {return false}
        for (index,text) in labels {
            guard run.annotate(index,text) else {return false}
        }
        next.clusterRuns?[a] = run
        var list = next.pages
        for p in list.indices {
            for i in list[p].figures.indices where list[p].figures[i].map?.cluster == id {
                list[p].figures[i].map?.hasNamedGroups = run.groupAnnotations != nil
            }
        }
        if list != next.pages {next.setPages(list,active:next.currentLayout.id)}
        project = next
        if panel == .layout {refreshLayout()}
        return true
    }
    func renameClustering(_ text:String) {
        guard let run = project.cluster, let i = project.clusterRuns?.firstIndex(where:{$0.id == run.id}) else {return}
        project.clusterRuns?[i].name = text.trimmingCharacters(in:.whitespacesAndNewlines)
    }
}
