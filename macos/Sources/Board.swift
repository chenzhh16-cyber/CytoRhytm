import SwiftUI

struct BoardTile {
    let image: CGImage?
    let bins: [Int]?
    let axes: [Domain]
    let count, visible: Int
    var piled = 0
    var additional = [BoardTile]()
    var mapCounts:MapCounts?
}

extension Workspace {
    func name(_ panel: Panel) -> String {
        switch panel {
        case .layout: return tr("Layout","排图")
        case .board: return tr("Workspace","工作区")
        case .gating: return tr("Gating","圈门")
        case .compensation: return tr("Compensation","补偿")
        case .umap: return "UMAP"
        case .clusters: return tr("Populations","分群")
        case .statistics: return tr("Statistics","统计")
        case .cycle: return tr("Cell cycle","细胞周期")
        }
    }
    func label(_ name: String) -> String {
        frame?.channels.first{$0.name == name}?.label ?? name
    }
    @MainActor func popBoard() {
        if boardWindow == nil {
            let w = NSWindow(contentRect:NSRect(x:0,y:0,width:1180,height:740),
                             styleMask:[.titled,.closable,.resizable,.miniaturizable],backing:.buffered,defer:false)
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView:BoardView(m:self,standalone:true))
            w.contentMinSize = NSSize(width:840,height:520)
            w.center()
            boardWindow = w
        }
        boardWindow?.title = "CytoRhytm · " + name(.board)
        boardWindow?.makeKeyAndOrderFront(nil)
        navigate(.gating)
        refreshBoard()
    }
}

struct BoardView: View {
    @ObservedObject var m: Workspace
    var standalone = false
    @State private var drop = false
    @State private var filter = ""
    @State private var columns = 2
    private var order: [Int] { m.project.board ?? [] }
    private var list: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Text(m.tr("Samples","样本")).sectionHeading()
                Text(m.project.paths.count.formatted()).supporting()
                Spacer()
                if let frame = m.frame {SampleGroupsButton(m:m,frame:frame).labelStyle(.iconOnly).help(m.tr("Sample groups","样本分组"))}
                Button(m.tr("Add all","全部加入")) { m.place(Array(m.project.paths.indices)) }
                    .buttonStyle(.plain).foregroundStyle(Theme.green)
            }.padding(.horizontal,6).frame(height:25)
            SearchField(placeholder:m.tr("Find sample","搜索样本"),text:$filter)
            ScrollView {
                LazyVStack(spacing:3) {
                    ForEach(m.project.paths.indices,id:\.self) { i in
                        if let f = m.frame, f.samples.indices.contains(i),
                           filter.isEmpty || f.samples[i].label.localizedCaseInsensitiveContains(filter) {
                            let s = f.samples[i]
                            HStack(spacing:9) {
                                Image(systemName:order.contains(i) ? "checkmark" : "testtube.2")
                                    .foregroundStyle(order.contains(i) ? Theme.green : Theme.muted).frame(width:16)
                                Text(s.label).lineLimit(1).truncationMode(.middle).fontWeight(.medium)
                                Spacer(minLength:1)
                                Text(s.stats[0].count.formatted()).supporting().monospacedDigit()
                            }.padding(.horizontal,9).frame(height:35)
                            .background(order.contains(i) ? Theme.pale : .clear,in:RoundedRectangle(cornerRadius:7))
                            .contentShape(Rectangle()).help(s.file)
                            .onTapGesture(count:2){m.place([i])}
                            .draggable(URL(fileURLWithPath:m.project.paths[i]))
                        }
                    }
                }
            }
            Text(m.tr("Drag or double-click a sample","拖入或双击样本")).supporting().padding(.leading,6)
        }.padding(.horizontal,15).padding(.vertical,17).workbenchRail()
    }
    private var controls: some View {
        HStack(spacing:14) {
            Picker(m.tr("Parent","父门"),selection:Binding(get:{m.project.focus},set:{m.choose(focus:$0)})) {
                ForEach(m.project.orderedTree(),id:\.0) { id,_ in Text(m.gateLabel(id)).tag(id) }
            }.pickerStyle(.menu).buttonStyle(.borderless).frame(maxWidth:215)
            Text(m.label(m.project.x) + " × " + (m.project.isHistogram ? (m.project.histogramMode ?? .count).title(m) : m.label(m.project.y)))
                .lineLimit(1).truncationMode(.middle).supporting()
            Spacer()
            Picker("",selection:$columns) { ForEach(1...4,id:\.self){Text("\($0)").tag($0)} }
                .pickerStyle(.segmented).labelsHidden().frame(width:114).help(m.tr("Columns","列数"))
            Button { m.savePNG(for:.board) } label:{ Image(systemName:"photo") }
                .disabled(order.isEmpty).help(m.tr("Export workspace PNG","导出工作区 PNG"))
            if !standalone {
                Button { m.popBoard() } label:{Image(systemName:"macwindow.on.rectangle") }
                    .help(m.tr("Open in a new window","在新窗口打开"))
            }
        }.buttonStyle(.plain).padding(.horizontal,22).frame(height:Theme.bar)
    }
    var body: some View {
        HStack(spacing:0) {
            list
            VStack(spacing:0) {
                controls
                Divider()
                ZStack {
                    Color.white.opacity(0.001)
                    if order.isEmpty {
                        VStack(spacing:14) {
                            Image(systemName:"rectangle.split.2x2").font(.system(size:34)).foregroundStyle(Theme.green)
                            Text(m.tr("Drop samples here","把样本拖到这里")).font(.title3.weight(.medium))
                            Text(m.tr("Drag from Samples or Finder to compare tubes.","从左侧样本列表或访达拖入，在同一父门下比较各管。")).supporting()
                            Button(m.tr("Add all samples","加入全部样本")) { m.place(Array(m.project.paths.indices)) }
                                .buttonStyle(ActionStyle(primary:true))
                        }
                    } else {
                        ScrollView {
                            LazyVGrid(columns:Array(repeating:GridItem(.flexible(),spacing:16),count:min(columns,order.count)),spacing:18) {
                                ForEach(order,id:\.self) { i in
                                    BoardCard(m:m,i:i)
                                        .contextMenu { Button(m.tr("Add to Layout","加入排图")) { m.pin(i) } }
                                        .draggable("tube:"+m.project.fingerprints[i])
                                        .contentShape(Rectangle()).onTapGesture(count:2) {
                                            m.navigate(.gating); m.choose(sample:i); m.showMain?()
                                        }.overlay(alignment:.topTrailing) {
                                            Button {m.removeTile(i)} label:{Image(systemName:"xmark").font(.caption).padding(7)}
                                                .buttonStyle(.plain).foregroundStyle(Theme.muted)
                                                .help(m.tr("Remove from workspace","移出工作区"))
                                        }
                                }
                            }.padding(22)
                        }
                    }
                }
                .overlay { if drop {RoundedRectangle(cornerRadius:10).stroke(Theme.green,lineWidth:2)} }
                .dropDestination(for:URL.self) { urls,_ in m.boardDrop(urls) } isTargeted:{ drop = $0 }
                if !order.isEmpty {
                    Divider()
                    Text(m.tr("Double-click a plot to gate · Axes follow Gating · Automatic ranges vary by tube",
                              "双击图形进入圈门 · 坐标跟随圈门页 · 自动范围按各管计算")).supporting().padding(9)
                }
            }.canvasPane()
        }.disabled(m.busy != nil).overlay { if standalone && m.busy != nil { ProgressView() } }
            .background(.white).tint(Theme.green)
            .font(.system(size:13)).foregroundStyle(Theme.ink)
            .environment(\.locale,Locale(identifier:m.language.rawValue))
    }
}

struct BoardCard: View {
    @ObservedObject var m: Workspace
    let i: Int
    var body: some View {
        VStack(alignment:.leading,spacing:5) {
            if let f = m.frame, f.samples.indices.contains(i) {
                Text(f.samples[i].label).lineLimit(1).truncationMode(.middle).fontWeight(.semibold).padding(.trailing,25)
                if m.tiles[i]?.axes.isEmpty == true {
                    Text(m.tr("Gate unavailable in this tube","本管无此门")).supporting()
                        .frame(maxWidth:.infinity,minHeight:130)
                } else if let tile = m.tiles[i] {
                    Text(m.gateLabel(m.project.focus) + " · " + tile.count.formatted() +
                        (tile.piled > 0 ? m.tr(" · \(tile.piled) on edges"," · 贴边 \(tile.piled)") : ""))
                        .supporting().monospacedDigit()
                    ZStack {
                        if let bins = tile.bins { HistogramPlot(series:HistogramSeries(bins,mode:m.project.histogramMode ?? .count,total:tile.count),miniature:true) }
                        else if let image = tile.image { Image(decorative:image,scale:1).resizable() }
                        Canvas {ctx,size in
                            for gate in m.project.gatesFor(i).compactMap(m.project.visibleGate) {
                                let outline = GateOutline(gate,axes:tile.axes,size:size)
                                ctx.stroke(outline.path,with:.color(.white.opacity(0.9)),lineWidth:3)
                                ctx.stroke(outline.path,with:.color(Theme.ink),lineWidth:1.2)
                            }
                        }
                        if tile.visible == 0 {Text(m.tr("No visible events","视野内无事件")).supporting()}
                    }.aspectRatio(1,contentMode:.fit).clipped().border(Theme.border,width:0.7)
                    Text(m.label(m.project.x) + " × " + (tile.bins == nil ? m.label(m.project.y) : (m.project.histogramMode ?? .count).title(m)))
                        .font(.caption).lineLimit(1).frame(maxWidth:.infinity)
                } else { ProgressView().frame(maxWidth:.infinity,minHeight:130) }
            }
        }.frame(maxWidth:570)
    }
}
