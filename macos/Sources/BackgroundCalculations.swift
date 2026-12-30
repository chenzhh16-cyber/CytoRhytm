import SwiftUI

// The interactive bridge stays warm and never waits behind a report, a page of
// figures or an export. Each worker owns its own Python session and Metal buffers.
final class BackgroundCalculations: ObservableObject {
    enum Key: Hashable {
        case gates, layout, map, population, cycle, table(UUID), workspace, export(UUID), handoff(UUID), tool(Panel)
        var isExport: Bool {
            switch self {
            case .export, .handoff: return true
            default: return false
            }
        }
    }
    private struct Request {
        let id: UUID
        let key: Key
        let title: String
        let start: () -> Void
    }
    let worker:Bridge
    lazy var raster = Raster() // worker queue only
    private var waiting = [Request]()
    private var running: Request?
    private var idleRelease: DispatchWorkItem?
    private var releaseWhenIdle = false
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask:[.warning,.critical],queue:.main)
    init(gateStore:URL) {
        worker = Bridge(background:true,gateStore:gateStore)
        pressure.setEventHandler { [weak self] in
            guard let self else {return}
            self.idleRelease?.cancel()
            if self.active {
                self.releaseWhenIdle = true
                return
            }
            self.worker.cancel()
        }
        pressure.resume()
    }
    func update(_ key:Key,_ status:String) {
        if running?.key == key {title = status}
    }
    @Published private(set) var title: String?
    var active: Bool { running != nil || !waiting.isEmpty }
    var canCancel: Bool {
        guard let key = running?.key else { return false }
        switch key {
        case .gates, .export: return false
        default: return true
        }
    }
    func contains(_ key: Key) -> Bool { running?.key == key || waiting.contains { $0.key == key } }

    func submit<T>(_ key:Key, _ title:String, workspace:Workspace,
                   work:@escaping (Bridge,Int) throws -> T,
                   apply:@escaping (T) -> Void) {
        let id = UUID()
        waiting.removeAll { $0.key == key }
        waiting.append(Request(id:id,key:key,title:title) { [weak self] in
            guard let self else {return}
            let token = self.worker.ticket()
            self.worker.queue.async {
                let result = Result { try work(self.worker,token) }
                DispatchQueue.main.async {
                    self.finish(id,workspace:workspace) {
                        switch result {
                        case .success(let output): apply(output)
                        case .failure(let error): workspace.failure = error.localizedDescription
                        }
                    }
                }
            }
        })
        startNext()
    }

    private func startNext() {
        guard running == nil else {return}
        idleRelease?.cancel()
        guard !waiting.isEmpty else {
            title = nil
            if releaseWhenIdle {
                releaseWhenIdle = false
                worker.cancel()
                return
            }
            // The worker may hold an entire second copy of a large panel.
            let release = DispatchWorkItem { [weak self] in
                guard let self, !self.active else {return}
                self.worker.cancel()
            }
            idleRelease = release
            let seconds:Double = ProcessInfo.processInfo.physicalMemory <= (8 << 30) ? 45 : 180
            DispatchQueue.main.asyncAfter(deadline:.now()+seconds,execute:release)
            return
        }
        let next = waiting.removeFirst()
        running = next
        title = next.title
        next.start()
    }
    private func finish(_ id:UUID, workspace:Workspace, publish:@escaping () -> Void) {
        guard let current = running, current.id == id else {return}
        // Let an atomic gate edit finish before merging a result into the document.
        if workspace.busy != nil && !current.key.isExport {
            DispatchQueue.main.asyncAfter(deadline:.now()+0.02) {
                self.finish(id,workspace:workspace,publish:publish)
            }
            return
        }
        if !waiting.contains(where:{$0.key == current.key}) { publish() }
        guard running?.id == id else {return}
        running = nil
        startNext()
    }
    func cancel() {
        guard canCancel else {return}
        stopCurrent()
    }
    private func stopCurrent() {
        worker.cancel()
        running = nil
        startNext()
    }
    func reset() {
        waiting.removeAll { !$0.key.isExport }
        if running?.key.isExport == false {stopCurrent()}
        else if !active {worker.cancel()}
    }
}

struct BackgroundStatus: View {
    @ObservedObject var tasks: BackgroundCalculations
    let m: Workspace
    var body: some View {
        if let title = tasks.title {
            ProgressView().controlSize(.small)
            Text(title).lineLimit(1)
            if tasks.canCancel {
                Button(m.tr("Cancel","取消"),action:tasks.cancel).buttonStyle(.plain).foregroundStyle(Theme.green)
            }
        } else {
            if !m.note.isEmpty && (m.panel != .gating || m.note != m.scopeNote) {
                Text(m.note).lineLimit(1).truncationMode(.middle).help(m.note)
            }
            if let url = m.exportURL {
                Button(m.tr("Show in Finder","在访达中显示")) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    .buttonStyle(.plain).foregroundColor(Theme.green)
            }
        }
    }
}

extension Workspace {
    func calculate<T>(_ key:BackgroundCalculations.Key,_ title:String,
                      work:@escaping (Bridge,Int) throws -> T,apply:@escaping (T) -> Void) {
        calculations.submit(key,title,workspace:self,work:work,apply:apply)
    }
}

extension Project {
    func samePanelInputs(_ other:Project) -> Bool {
        paths == other.paths && fingerprints == other.fingerprints && mode == other.mode && tubeModes == other.tubeModes &&
        residual == other.residual && wspMatrices == other.wspMatrices && wspTime == other.wspTime &&
        exclusions == other.exclusions
    }
    func sameGateInputs(_ other:Project) -> Bool {
        samePanelInputs(other) && fingerprints.indices.allSatisfy { gatesFor($0) == other.gatesFor($0) }
    }
    func matchesAnalysis(_ original:Project,_ options:AnalysisOptions) -> Bool {
        guard mode == original.mode, tubeModes == original.tubeModes, residual == original.residual,
              wspMatrices == original.wspMatrices, wspTime == original.wspTime else {return false}
        if options.kind == .statistics && (options.methods ?? ["graphGeoMean"]).contains(where:{["mode","graphGeoMean"].contains($0)}) &&
            options.features.contains(where:{scales[$0] != original.scales[$0]}) {return false}
        return options.indices.allSatisfy { i in
            guard fingerprints.indices.contains(i),original.fingerprints.indices.contains(i),
                  fingerprints[i] == original.fingerprints[i] else {return false}
            let sha = fingerprints[i]
            return gatesFor(i) == original.gatesFor(i) && exclusions?[sha] == original.exclusions?[sha]
        }
    }
}
