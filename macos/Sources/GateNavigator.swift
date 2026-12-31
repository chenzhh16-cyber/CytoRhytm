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
           item.dots == p.source.dotSize, item.full == (p.source.fullRange == true), item.fitGate == p.source.fitGate, item.density == p.source.density,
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
                        for gate in doc.activeGates.compactMap(doc.visibleGate) where highlight == nil || highlight == gate.id {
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
    private func axis(_ name:String) -> String {
        let marker = m.frame?.channels.first{$0.name == name}?.marker ?? ""
        return marker.isEmpty ? name : marker
    }

    private var side:CGFloat {min(142,width-12)}
    private func preview(_ figure:Figure, id:String, pair:String, hint:String) -> some View {
        let active = id == (m.selectedOutline ?? m.project.focus)
        return Button {m.reviewGate(id)} label: {
            VStack(spacing:4) {
                PlotThumbnail(m:m,item:figure,highlight:id)
                    .frame(width:side,height:side)
                    .overlay(Rectangle().strokeBorder(active ? Theme.green : .clear,lineWidth:1.5))
                Text(pair).font(.system(size:10)).foregroundStyle(Theme.muted)
                    .minimumScaleFactor(0.85).truncationMode(.middle)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).help(hint)
        .accessibilityLabel(hint)
    }
    private func population(_ id:String, name:String) -> some View {
        let active = id == m.project.focus
        let stat = m.sample?.stats.first{$0.id == id}
        return Button {m.choose(focus:id)} label: {
            VStack(spacing:3) {
                HStack(spacing:3) {
                    Text(name).font(.system(size:12,weight:.semibold)).truncationMode(.middle)
                    Spacer(minLength:0)
                    Image(systemName:active ? "checkmark.circle.fill" : "chevron.right")
                        .font(.system(size:10,weight:.medium))
                }.foregroundStyle(active ? Theme.green : Theme.ink)
                HStack(spacing:2) {
                    Text(stat?.count.formatted() ?? "—")
                    Spacer(minLength:0)
                    Text(percent(stat?.pct_parent))
                }.font(.system(size:10.5)).monospacedDigit().foregroundStyle(Theme.muted)
            }.frame(maxWidth:side).contentShape(Rectangle())
        }.buttonStyle(.plain).help(m.tr("Enter population","进入群体")+" · "+name)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
    private func entry(_ gate:Gate) -> some View {
        let id = gate.id, active = gate.id == (m.selectedOutline ?? m.project.focus)
        let membership = gate.kind == "membership"
        let figure = m.project.lineagePlot(id)
        let name = m.gateLabel(id)
        let pair = figure.map != nil ? "UMAP 1 × UMAP 2" : figure.histogram ? axis(figure.x) : axis(figure.x)+" × "+axis(figure.y)
        let action = membership ? m.tr("Show population","查看群体") : m.tr("Show gate on parent","在父群中查看此门")
        let hint = "\(action) · \(m.gateLabel(gate.parent)) → \(name)\n\(pair)"
        return VStack(spacing:4) {
            preview(figure,id:id,pair:pair,hint:hint)
            population(id,name:name)
        }.lineLimit(1).padding(6).frame(width:width)
        .background(active ? Theme.pale : Theme.surface,in:RoundedRectangle(cornerRadius:7))
        .contextMenu {
            Button(action) {m.reviewGate(id)}
            Button(m.tr("Enter population","进入群体")) {m.choose(focus:id)}
            Button(m.tr("Add to Layout","加入排图")) {m.pinFigure(figure)}
            Button(m.tr("Delete gate","删除门"),role:.destructive){m.delete(id)}
        }
    }
    var body: some View {
        let doc = m.project
        let path = Array(doc.ancestry(doc.focus,doc.selected).reversed())
        let children = doc.activeGates.filter {
            $0.parent == doc.focus && ($0.kind != "membership" || doc.hasPopulation($0.id))
        }
        VStack(alignment:.leading,spacing:7) {
            HStack {
                Text(path.isEmpty ? m.tr("Child gates","子门") : m.tr("Gate path","门路径"))
                    .font(.system(size:12,weight:.semibold))
                Spacer()
                Text(String(path.isEmpty ? children.count : path.count)).font(.system(size:10)).monospacedDigit()
            }.foregroundStyle(Theme.muted).padding(.horizontal,5)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing:7) {
                        ForEach(path) { gate in entry(gate).id(gate.id) }
                        if !path.isEmpty && !children.isEmpty {
                            Divider()
                            Text(m.tr("Child gates","子门")).font(.system(size:11,weight:.medium))
                                .foregroundStyle(Theme.muted).frame(maxWidth:.infinity,alignment:.leading).padding(.leading,5)
                        }
                        ForEach(children) { gate in entry(gate).id(gate.id) }
                    }.padding(.vertical,2)
                }.onAppear {proxy.scrollTo(doc.focus,anchor:.center)}
                .onChange(of:doc.focus) { _,name in proxy.scrollTo(name,anchor:.center) }
            }
        }.frame(width:width)
    }
}
