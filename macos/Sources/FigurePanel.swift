import SwiftUI

extension Figure {
    static let panelWidth = 440.0
    var legendColumns:Int {
        if let map {return map.cluster != nil ? 6 : 2}
        return 2
    }
    var panelHeight:Double {
        let count = map?.legendSlots ?? overlay?.layers.count ?? 0
        return 478 + 21 * Double((count + legendColumns - 1)/legendColumns)
    }
}

struct FigurePanel:View {
    @ObservedObject var m:Workspace
    let frame:Frame, item:Figure
    var preview:BoardTile?
    private var tile:BoardTile? {preview ?? m.layouts[item.id]}
    private var mode:HistogramMode {item.mode ?? .count}
    private var legend:[MapKey] {
        if let map = item.map,let run = m.project.embeddings?.first(where:{$0.id == map.run}) {
            if let cluster = m.project.clusterRuns?.first(where:{$0.id == map.cluster}) {
                return (tile?.mapCounts?.clusters ?? []).map { id in
                    let name = id == 0 ? m.tr("Unassigned","未分群") : cluster.options.group(id-1)
                    return MapKey(label:name,color:LinkedMap.clusterColor(id))
                }
            }
            if map.gradient {return []}
            return run.options.indices.filter{map.filter.tube == nil || map.filter.tube == $0}.map { i in
                MapKey(label:frame.samples[i].label,color:LinkedMap.tubes[i % LinkedMap.tubes.count])
            }
        }
        return (item.overlay?.layers ?? []).map {layer in
            let tube = frame.samples.first{$0.sha == layer.sha}?.label ?? "—"
            return MapKey(label:tube+" · "+m.gateLabel(layer.gate),color:layer.color)
        }
    }
    private func key(_ keys:[MapKey]) -> some View {
        let columns = item.legendColumns
        return VStack(spacing:2) {
            ForEach(0..<((keys.count+columns-1)/columns),id:\.self) { i in
                HStack(spacing:6) {
                    ForEach(0..<columns,id:\.self) { j in
                        let k = i*columns+j
                        if k < keys.count {
                            HStack(spacing:5) {
                                Circle().fill(Color(plotRGB:keys[k].color)).frame(width:8,height:8)
                                Text(keys[k].label).lineLimit(1).truncationMode(.middle).help(keys[k].label)
                            }.frame(maxWidth:.infinity,alignment:.leading)
                        } else {Color.clear.frame(maxWidth:.infinity)}
                    }
                }.frame(height:18)
            }
        }.font(.system(size:12)).padding(.leading,56)
    }
    private func heading(_ title:String,_ detail:String) -> some View {
        VStack(alignment:.leading,spacing:5) {
            Text(title).font(.system(size:14,weight:.semibold)).padding(.trailing,32).help(title)
            Text(detail).supporting().help(detail)
        }.lineLimit(1).truncationMode(.middle)
    }
    private func axes(_ figure:some View,_ x:Domain,_ y:Domain) -> some View {
        figure.aspectRatio(1,contentMode:.fit).clipped().border(Theme.border)
            .padding(.leading,56).padding(.trailing,14).padding(.top,7).padding(.bottom,36)
            .overlay {
                FigureAxes(x:x,y:y,xLabel:m.label(item.x),yLabel:item.histogram ? mode.title(m) : m.label(item.y))
            }
    }
    private func ordinary(_ doc:Project,_ tile:BoardTile) -> some View {
        let sample = frame.samples[doc.selected]
        let stat = sample.stats.first{$0.id == item.gate}
        let series = tile.bins.map{HistogramSeries($0,mode:mode,total:tile.count)}
        return VStack(alignment:.leading,spacing:5) {
            heading(sample.label,m.gateLabel(item.gate)+"  ·  "+tile.count.formatted()+"  ·  "+percent(stat?.pct_parent))
            axes(ZStack {
                Color.white
                if let series {HistogramPlot(series:series,miniature:true)}
                else if let image = tile.image {Image(decorative:image,scale:1).resizable()}
                Canvas { ctx,size in
                    var boxes = [CGRect]()
                    for gate in doc.activeGates.compactMap(doc.visibleGate) {
                        let shape = GateOutline(gate,axes:tile.axes,size:size)
                        ctx.stroke(shape.path,with:.color(Theme.ink),lineWidth:1.3)
                        let share = sample.stats.first{$0.id == gate.id}?.pct_parent
                        let label = gate.id + "  " + percent(share)
                        let box = shape.labelRect(label,size:size,avoiding:boxes)
                        boxes.append(box)
                        ctx.fill(Path(box),with:.color(.white.opacity(0.86)))
                        ctx.draw(Text(label).font(.system(size:10,weight:.medium)).foregroundColor(Theme.ink),
                                 in:box.insetBy(dx:4,dy:2))
                    }
                }
            },tile.axes[0],series?.axis ?? tile.axes[1])
        }
    }
    private func overlay(_ style:OverlayStyle,_ tile:BoardTile) -> some View {
        let tiles = [tile]+tile.additional
        let peak = tiles.compactMap{t in t.bins.map{mode.values($0,total:t.count).max() ?? 0}}.max() ?? 0
        let vertical = item.histogram ? mode.axis(peak:peak) : tile.axes[1]
        let label = item.histogram ? m.tr("Histogram","峰图") : m.tr("Scatter","散点图")
        let n = style.layers.count
        let title = label + "  ·  " + m.tr("\(n) layers","\(n) 个图层")
        let detail = m.label(item.x) + "  ×  " + (item.histogram ? mode.title(m) : m.label(item.y))
        return VStack(alignment:.leading,spacing:5) {
            heading(title,detail)
            axes(ZStack {
                Color.white
                ForEach(0..<min(n,tiles.count),id:\.self) { i in
                    let layer = style.layers[i], color = Color(plotRGB:layer.color)
                    if let bins = tiles[i].bins {
                        HistogramPlot(series:HistogramSeries(bins,mode:mode,total:tiles[i].count,axis:vertical),
                                      miniature:true,color:color,fill:style.fill).opacity(layer.opacity)
                    } else if let image = tiles[i].image {
                        color.mask(Image(decorative:image,scale:1).resizable()).opacity(layer.opacity)
                    }
                }
            },tile.axes[0],vertical)
        }
    }
    private func mapDetails(_ map:MapSource,_ run:Embedding,_ tile:BoardTile) -> String {
        var parts = [run.details.count < run.details.available ? m.tr("Preview","抽样") : m.tr("Full","全量"),tile.count.formatted()]
        if map.gateOnly == true,let tube = map.filter.tube,
           let total = frame.samples[tube].stats.first(where:{$0.id == map.filter.gate})?.count {
            parts[1] += " / "+total.formatted()+m.tr(" mapped"," 有坐标")
        }
        if let cluster = m.project.clusterRuns?.first(where:{$0.id == map.cluster}) {
            parts.append(cluster.name)
            if !cluster.current(m.project) {parts.append(m.tr("Original labels","原分群标签"))}
        } else if let scale = tile.mapCounts?.colorScale {
            parts.append(m.label(scale.channel)+" · "+m.scaleName(scale.scale))
        } else if map.gradient {parts.append(m.label(map.filter.color))}
        if let hits = tile.mapCounts?.selected {
            let kind = map.groups == nil ? m.tr("Selection","选区") : m.tr("Groups","所选群体")
            parts.append((map.filter.gate.map(m.gateLabel) ?? kind)+" "+hits.formatted())
        }
        if let n = tile.mapCounts?.outside,n > 0 {parts.append(m.tr("\(n) outside","图外 \(n)"))}
        return parts.joined(separator:"  ·  ")
    }
    private func mapPanel(_ map:MapSource,_ image:CGImage,_ tile:BoardTile) -> some View {
        VStack(alignment:.leading,spacing:5) {
            if let index = m.project.embeddings?.firstIndex(where:{$0.id == map.run}),let run = m.project.embeddings?[index] {
                let tube = map.filter.tube.map{frame.samples[$0].label} ?? m.tr("All tubes","全部样本")
                let population = map.gateOnly == true ? map.filter.gate ?? run.options.parent : run.options.parent
                heading("UMAP \(index+1)  ·  "+m.gateLabel(population)+"  ·  "+tube,mapDetails(map,run,tile))
            }
            if map.gateOnly == true,tile.axes.count == 2 {
                Image(decorative:image,scale:1).resizable().aspectRatio(1,contentMode:.fit).border(Theme.border)
                    .padding(.leading,56).padding(.trailing,14).padding(.top,7).padding(.bottom,36)
                    .overlay {FigureAxes(x:tile.axes[0],y:tile.axes[1],xLabel:"UMAP 1",yLabel:"UMAP 2")}
            } else {
            Image(decorative:image,scale:1).resizable().aspectRatio(1,contentMode:.fit).border(Theme.border)
                .padding(.leading,56).padding(.trailing,14).padding(.top,7).padding(.bottom,36)
                .overlay(alignment:.bottom) {
                    if let scale = tile.mapCounts?.colorScale {
                        HStack {
                            Text("UMAP 1").fixedSize()
                            MapScaleBar(scale:scale)
                        }.padding(.leading,56).padding(.trailing,14)
                    } else { Text("UMAP 1").padding(.bottom,4) }
                }
                .overlay(alignment:.leading) {Text("UMAP 2").rotationEffect(.degrees(-90))}
                .font(.system(size:11,weight:.semibold))
            }
        }
    }
    var body:some View {
        VStack(alignment:.leading,spacing:4) {
            if let tile {
                if let map = item.map,let image = tile.image {mapPanel(map,image,tile)}
                else if let style = item.overlay {overlay(style,tile)}
                else if let doc = item.source(m.project) {ordinary(doc,tile)}
                if !legend.isEmpty {key(legend)}
                let outside = ([tile]+tile.additional).reduce(0){$0+$1.count-$1.visible}
                if outside > 0 {
                    Text(m.tr("\(outside.formatted()) outside axes","坐标外 \(outside.formatted()) 个")).supporting().padding(.leading,56)
                }
            } else if let map = item.map, !map.exists(in:m.project) || m.layoutIssues[item.id] != nil {
                Text(m.layoutIssues[item.id] ?? m.tr("UMAP source missing. Restore the gate or remove this plot.","UMAP 来源缺失，请恢复原门或移出此图。"))
                    .foregroundStyle(.orange).frame(minHeight:110)
            } else if item.map == nil && item.layerSources(m.project) == nil {
                Text(m.tr("Missing gate. Restore it or remove the layer or plot.","缺少门，请恢复该门或移除相应图层或图形。"))
                    .foregroundStyle(.orange).frame(minHeight:110)
            } else {ProgressView().frame(maxWidth:.infinity,minHeight:110)}
        }.foregroundStyle(Theme.ink)
    }
}
