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
        let tubes = map.totals.keys.filter{ map.filter.tube == nil || map.filter.tube == $0 }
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

extension Workspace {
    func mapFigure(_ run:Embedding,filter:MapFilter,groups:Set<Int>? = nil) -> Figure {
        let cluster = filter.color == MapFilter.byCluster ? project.cluster : nil
        let slots = cluster.map { c in groups?.isEmpty == false ? groups!.count : c.options.k + (groups == nil ? 1 : 0) }
        let sampleKeys = filter.color.isEmpty ? (filter.tube == nil ? run.options.indices.count : 1) : 0
        var f = Figure(project,filter.tube ?? run.options.indices[0])
        f.map = MapSource(run:run.id,filter:filter,cluster:cluster?.id,groups:groups,legendSlots:slots ?? sampleKeys)
        return f
    }
    func currentMapFigure() throws -> (Figure,BoardTile) {
        if let map = linked, let run = project.embeddings?[map.index] {
            return (mapFigure(run,filter:map.filter),BoardTile(map:map))
        }
        if let index = project.embeddingIndex,let run = project.embeddings?[index],let link = population,
           let image = link.embedding {
            let f = link.filter
            let filter = MapFilter(x:f.x,y:f.y,color:MapFilter.byCluster,tube:f.tube)
            let ids = link.preview.indices.filter{ link.preview[$0] > 0 && (f.groups.isEmpty || f.groups.contains($0)) }
            var tile = BoardTile(image:image,bins:nil,axes:[],count:link.mapped,visible:link.mapped)
            tile.mapCounts = MapCounts(selected:f.groups.isEmpty ? nil : link.highlighted,outside:0,clusters:ids.map{$0+1})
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
    // Refit only on demand, once per affected run, never during a drag.
    func ensureMap(_ doc:inout Project,index:Int,token:Int,worker:Bridge? = nil) throws -> Embedding {
        let bridge = worker ?? self.bridge
        guard let runs = doc.embeddings,runs.indices.contains(index) else {throw Failure("Missing UMAP")}
        let old = runs[index]
        if old.current(doc) {return old}
        var fresh = try bridge.fit(doc,old.options,token,progress:analysisProgress("UMAP",token,worker:bridge))
        fresh.inheritSelection(from:old)
        doc.embeddings?[index] = fresh
        return fresh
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
