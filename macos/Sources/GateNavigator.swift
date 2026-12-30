import SwiftUI

// Requests are made by visible thumbnails only. Submit a single read at a time
// so a long tree cannot block the next gate edit behind a batch of previews.
@MainActor
private final class ThumbnailQueue {
    static let shared = ThumbnailQueue()
    private var active = false
    private var waiting = [CheckedContinuation<Void,Never>]()
    private func acquire() async {
        if !active { active = true; return }
        await withCheckedContinuation { waiting.append($0) }
    }
    func tile(_ m: Workspace, _ figure: Figure, _ viewport: UUID) async throws -> BoardTile {
        await acquire()
        defer {
            if waiting.isEmpty {active = false}
            else {waiting.removeFirst().resume()}
        }
        try Task.checkCancellation()
        guard m.viewport == viewport else {throw CancellationError()}
        return try await m.loadThumbnail(figure,token:m.bridge.ticket())
    }
}

extension Workspace {
    func loadThumbnail(_ figure:Figure, token:Int) async throws -> BoardTile {
        let doc = project
        let unavailable = Failure(tr("Historical UMAP. Recompute from the UMAP page.","历史 UMAP，请到 UMAP 页面手动重算。"))
        return try await withCheckedThrowingContinuation { continuation in
            let work = DispatchWorkItem {
                continuation.resume(with:Result {
                    if let map = figure.map {
                        // Scrolling through a gallery must never launch a new fit.
                        guard map.gateOnly == true, let run = doc.embeddings?.first(where:{$0.id == map.run}),
                              run.current(doc) else {throw unavailable}
                        return try GateProjection.render(doc,figure:figure,run:run,bridge:self.bridge,token:token).tile
                    }
                    guard let source = figure.source(doc) else {throw CancellationError()}
                    return try self.makeTile(source,token,large:false)
                })
            }
            bridge.queue.async(execute:work)
        }
    }
}

struct PlotThumbnail: View {
    @ObservedObject var m: Workspace
    let item: Figure
    var highlight: String?
    @State private var tile: BoardTile?
    @State private var problem: String?
    private struct Key: Equatable {
        let view: Figure, revision: UUID
        let current: Bool
    }
    private var existing: BoardTile? {
        if let map = item.map {
            if let projection = m.gateProjection, projection.figure.map == map {return projection.tile}
            if let pinned = m.project.currentLayout.figures.first(where:{$0.map == map}) {return m.layouts[pinned.id]}
            return nil
        }
        if let f = m.frame, item.viewKey == Figure(m.project,m.project.selected).viewKey {
            return BoardTile(image:m.image,bins:item.histogram ? f.histogram : nil,axes:f.axes,count:f.count,
                             visible:f.visibleCount(histogram:item.histogram),piled:f.outsideCount(histogram:item.histogram))
        }
        if let p = m.parentPreview, item.sha == m.sample?.sha, p.source.focus == item.gate,
           item.x == p.source.x, item.y == p.source.y, item.histogram == p.source.isHistogram,
           item.xScale == p.source.scales[item.x], item.yScale == p.source.scales[item.y],
           item.full == (p.source.fullRange == true), item.fitGate == p.source.fitGate, item.density,
           item.xLimits == p.source.ranges?[item.x], item.yLimits == p.source.ranges?[item.y] {
            return BoardTile(image:p.image,bins:p.histogram,axes:p.axes,count:p.count,visible:p.count)
        }
        return nil
    }
    var body: some View {
        let current = item.map.flatMap { map in m.project.embeddings?.first{$0.id == map.run}?.current(m.project) }
        let key = Key(view:item.viewKey,revision:m.viewport,current:current ?? true)
        ZStack {
            Color.white
            if let t = existing ?? tile {
                if let bins = t.bins {HistogramPlot(series:HistogramSeries(bins,mode:item.mode ?? .count,total:t.count),miniature:true)}
                else if let image = t.image {Image(decorative:image,scale:1).resizable().interpolation(.high)}
                if let doc = item.source(m.project) {
                    Canvas { ctx,size in
                        for gate in doc.activeGates.compactMap(doc.visibleGate) {
                            let shape = GateOutline(gate,axes:t.axes,size:size)
                            let selected = highlight == gate.id
                            if selected {ctx.fill(shape.area,with:.color(Theme.green.opacity(0.17)))}
                            ctx.stroke(shape.path,with:.color(.white.opacity(0.85)),lineWidth:selected ? 3 : 2)
                            ctx.stroke(shape.path,with:.color(selected ? Theme.green : Theme.ink),lineWidth:selected ? 1.8 : 0.9)
                        }
                    }
                }
            } else if let problem {
                Image(systemName:"exclamationmark.triangle").foregroundStyle(.orange).help(problem)
            } else {ProgressView().controlSize(.small)}
        }.environment(\.colorScheme,.light).clipped().border(Theme.border)
        .task(id:key) {
            tile = existing; problem = nil
            guard tile == nil else {return}
            do {
                try await Task.sleep(nanoseconds:60_000_000)
                let result = try await ThumbnailQueue.shared.tile(m,item,key.revision)
                if !Task.isCancelled { tile = result }
            } catch is CancellationError {} catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
    }
}

struct GateNavigator: View {
    @ObservedObject var m: Workspace
    let width: CGFloat
    private func entry(_ id:String, depth:Int, next:String?) -> some View {
        let active = id == m.project.focus
        let figure = m.project.lineagePlot(id)
        let stat = m.sample?.stats.first{$0.id == id}
        let name = m.gateLabel(id)
        let pair = figure.map != nil ? "UMAP 1 × UMAP 2" : figure.histogram ? figure.x : figure.x + " × " + figure.y
        return Button {
            if !active {m.openFigure(figure)}
        } label: {
            VStack(alignment:.leading,spacing:5) {
                PlotThumbnail(m:m,item:figure,highlight:next)
                    .frame(width:width-14,height:width-14)
                    .overlay(Rectangle().strokeBorder(active ? Theme.green : .clear,lineWidth:1.4))
                HStack(spacing:4) {
                    Image(systemName:active ? "checkmark.circle.fill" : depth == 0 ? "circle.grid.3x3" : "arrow.turn.down.right")
                        .font(.system(size:10))
                    Text(name).font(.system(size:12,weight:.semibold)).truncationMode(.middle)
                    Spacer(minLength:0)
                }.foregroundStyle(active ? Theme.green : Theme.ink)
                HStack(spacing:3) {
                    Text(stat?.count.formatted() ?? "—")
                    Spacer(minLength:1)
                    Text(percent(stat?.pct_parent))
                }.font(.system(size:10.5)).monospacedDigit().foregroundStyle(active ? Theme.green : Theme.muted)
            }.padding(6).lineLimit(1).frame(width:width)
            .background(Theme.surface)
            .contentShape(Rectangle())
        }.buttonStyle(.plain).help(name+" · "+pair)
        .accessibilityAddTraits(active ? .isSelected : [])
        .contextMenu {
            Button(m.tr("Add to Layout","加入排图")) {m.pinFigure(figure)}
            if id != "All" {Button(m.tr("Delete gate","删除门"),role:.destructive){m.delete(id)}}
        }
    }
    var body: some View {
        let nodes = m.project.lineage
        let current = nodes.firstIndex(where:{$0.0 == m.project.focus}) ?? 0
        VStack(alignment:.leading,spacing:7) {
            HStack {
                Text(m.tr("Gate path","门路径")).font(.system(size:12,weight:.semibold))
                Spacer()
                Text("\(current+1) / \(nodes.count)").font(.system(size:10)).monospacedDigit()
            }.foregroundStyle(Theme.muted).padding(.horizontal,5)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing:7) {
                        ForEach(nodes.indices,id:\.self) { i in
                            entry(nodes[i].0,depth:nodes[i].1,next:i < current ? nodes[i+1].0 : nil)
                                .id(nodes[i].0)
                        }
                    }.padding(.vertical,2)
                }.onAppear {proxy.scrollTo(m.project.focus,anchor:.center)}
                .onChange(of:m.project.focus) { _,name in proxy.scrollTo(name,anchor:.center) }
            }
        }.frame(width:width)
    }
}
