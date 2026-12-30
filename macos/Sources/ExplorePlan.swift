import Foundation

// The setup preview and the Run button must use the same dependency checks.
// New analyses and explicit refits always fit, even with identical parameters.
struct ExplorePlan {
    enum Step { case skip, reuse, markers, recut, train }
    let clusters:Step
    let map:Step

    init(_ doc:Project, _ options:AnalysisOptions?, _ fit:FitOptions?, reuse:Bool) {
        if let fit {
            let selected = doc.embeddingIndex.flatMap {doc.embeddings?[$0]}
            map = reuse && selected?.details.usesAdam == true && selected?.options == fit &&
                selected?.current(doc) == true ? .reuse : .train
        } else {map = .skip}
        guard var options else {clusters = .skip; return}
        if options.isSOM && options.metaMode == nil { options.metaMode = .standard }
        guard reuse, let run = doc.cluster, run.current(doc), options.sourceID == nil else {
            clusters = .train; return
        }
        let old = run.options
        var compare = old
        compare.sourceID = nil
        compare.mergedGroups = nil
        compare.markers = options.markers
        if compare == options {
            clusters = (old.markers ?? old.features) == (options.markers ?? options.features) ? .reuse : .markers
            return
        }
        // Stability requires additional fits. Never reuse a previous K's ARI.
        compare.k = options.k
        compare.stability = options.stability
        clusters = old.isSOM && old.k != options.k && options.stability != true &&
            run.result.model != nil && compare == options ? .recut : .train
    }

    func summary(_ m:Workspace) -> String {
        var parts = [String]()
        switch clusters {
        case .reuse: parts.append(m.tr("Keep clusters","沿用分群"))
        case .markers: parts.append(m.tr("Update marker columns only","分群不变，仅更新表型列"))
        case .recut: parts.append(m.tr("Recut saved SOM","沿用 SOM 网格，重切分群"))
        case .train: parts.append(m.tr("Train clusters","重新训练分群"))
        case .skip: break
        }
        if map == .reuse {parts.append(m.tr("Keep UMAP","沿用 UMAP 坐标"))}
        if map == .train {parts.append(m.tr("Fit UMAP","重新计算 UMAP"))}
        return parts.joined(separator:" · ")
    }
}
