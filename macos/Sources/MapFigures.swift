import SwiftUI

// Map sources live in the document. The image and counts only live in the view cache.
struct MapCounts {
    let selected:Int?, outside:Int
    let clusters:[Int]
    var colorScale:MapColorScale?
}
struct MapKey {
    let label:String, color:UInt32
}
extension BoardTile {
    init(map:LinkedMap,groups:Set<Int>? = nil) {
        let tubes = map.totals.keys.filter(map.includes)
        let n = tubes.reduce(0){$0 + (map.totals[$1] ?? 0)}
        let hits = tubes.reduce(0){$0 + (map.counts[$1] ?? 0)}
        self.init(image:map.left,bins:nil,axes:[],count:n,visible:n)
        let ids = map.groupTotals.keys.filter{ id in
            guard let groups,!groups.isEmpty else {return true}
            return groups.contains(id-1)
        }
        mapCounts = MapCounts(selected:map.highlighting ? hits : nil,outside:map.outside,clusters:ids.sorted(),colorScale:map.rows.colorScale)
    }
}

extension Project {
    func legendSlots(_ run:Embedding,_ filter:MapFilter) -> Int {
        let names = groupNames
        let indices = run.options.indices.filter{filter.includes($0,names:names)}
        if filter.color == MapFilter.byGroup {return Set(indices.map{names[$0]}).count}
        return filter.color.isEmpty ? indices.count : 0
    }
}

extension Workspace {
    func mapFigure(_ run:Embedding,filter:MapFilter,groups:Set<Int>? = nil) -> Figure {
        let cluster = filter.color == MapFilter.byCluster || groups != nil ? project.cluster : nil
        let slots = filter.color == MapFilter.byCluster ? cluster.map { c in groups?.isEmpty == false ? groups!.count : c.options.k + (groups == nil ? 1 : 0) } : nil
        let sampleKeys = project.legendSlots(run,filter)
        var f = Figure(project,filter.tube ?? run.options.indices[0])
        f.map = MapSource(run:run.id,filter:filter,cluster:cluster?.id,groups:groups,legendSlots:slots ?? sampleKeys)
        f.map?.hasNamedGroups = cluster?.groupAnnotations != nil
        return f
    }
    func currentMapFigure() throws -> (Figure,BoardTile) {
        if let map = linked, let run = project.embeddings?[map.index] {
            return (mapFigure(run,filter:map.filter),BoardTile(map:map))
        }
        if let index = project.embeddingIndex,let run = project.embeddings?[index],let link = population,
           let image = link.embedding {
            let f = link.filter
            var filter = MapFilter(x:f.x,y:f.y,color:f.bySampleGroup ? MapFilter.byGroup : MapFilter.byCluster,
                                   tube:f.tube,group:f.sampleGroup)
            filter.extent = f.extent
            let ids = link.preview.indices.filter{ link.preview[$0] > 0 && (f.groups.isEmpty || f.groups.contains($0)) }
            var tile = BoardTile(image:image,bins:nil,axes:[],count:link.mapped,visible:link.mapped)
            tile.mapCounts = MapCounts(selected:f.groups.isEmpty ? nil : link.highlighted,outside:link.outside,clusters:ids.map{$0+1})
            return (mapFigure(run,filter:filter,groups:f.groups),tile)
        }
        throw Failure(tr("No UMAP to display","没有可显示的 UMAP"))
    }
    func pinCurrentMap(show:Bool = false) {
        do {
            pinFigure(try currentMapFigure().0)
            if show {navigate(.layout)}
        } catch {failure = error.localizedDescription}
    }
}

struct RecomputeMapButton: View {
    @ObservedObject var m: Workspace
    let run: Embedding
    var body: some View {
        if run.options.indices.allSatisfy({m.project.hasPopulation(run.options.parent,in:$0)}) {
            Button(run.details.usesAdam ? m.tr("Run as new UMAP","另算一份 UMAP") :
                    m.tr("New UMAP with Adam","用 Adam 另算一份")) { m.recomputeMap(run.id) }
                .disabled(m.training || m.busy != nil || m.importing || m.umapPreparation != .ready)
                .help(m.tr("Use these settings on the current data and keep the original map","沿用原参数计算当前数据，保留原图"))
        } else {
            Text(m.tr("Restore the original parent first","请先恢复原父门")).foregroundStyle(.orange)
        }
    }
}

struct AddMapButton:View {
    @ObservedObject var m:Workspace
    var body:some View {
        Button {m.pinCurrentMap()} label: {Image(systemName:"rectangle.stack.badge.plus").barIcon()}
            .buttonStyle(.plain).foregroundStyle(Theme.green)
            .help(m.tr("Add linked UMAP to Layout","将联动的 UMAP 加入排图"))
    }
}
