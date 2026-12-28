import SwiftUI

struct FigureLayout: View {
    @ObservedObject var m: Workspace
    let frame: Frame
    @State private var expanded = Set<String>()
    @State private var filter = ""
    @State private var customize: Int?
    @State private var spacing = false
    private var figures: [Figure] { m.project.currentLayout.figures }
    private func drop(_ item: String?, before: UUID? = nil, point:CGPoint? = nil) -> Bool {
        guard let item, m.busy == nil else {return false}
        if item.hasPrefix("plot:") {
            let parts = item.split(separator:":")
            guard parts.count == 3, let i = m.project.fingerprints.firstIndex(of:String(parts[1])),
                  let j = Int(parts[2]) else { return false }
            let plots = m.project.gallery(i)
            guard plots.indices.contains(j) else {return false}
            m.pinFigure(plots[j],before:before,at:point)
            return true
        }
        if item.hasPrefix("tube:"), let i = m.project.fingerprints.firstIndex(of:String(item.dropFirst(5))) {
            var doc = m.project
            doc.selected = i
            guard doc.hasPopulation(doc.focus) else {return false}
            let plot = doc.gateFigure(doc.focus)
            m.pinFigure(plot,before:before,at:point)
            return true
        }
        guard let id = UUID(uuidString:item), figures.contains(where:{$0.id == id}) else {return false}
        m.moveFigure(id,before:before); return true
    }
    private func thumbnail(_ item: Figure, _ j: Int) -> some View {
        let run = item.map.flatMap { map in m.project.embeddings?.firstIndex{$0.id == map.run} }
        let pair = item.map != nil ? "UMAP 1 × UMAP 2" : m.label(item.x) + (item.histogram ? "" : " × " + m.label(item.y))
        let detail = run.map {m.tr("UMAP run \($0+1)","UMAP 第 \($0+1) 次")} ??
            (item.histogram ? m.tr("Histogram","直方图") : (item.density ? m.tr("Density","密度图") : m.tr("Scatter","散点图")))
        return HStack(spacing:9) {
            PlotThumbnail(m:m,item:item).frame(width:65,height:65)
            VStack(alignment:.leading,spacing:4) {
                Text(m.gateLabel(item.gate)).font(.system(size:12.5,weight:.semibold))
                Text(pair).supporting()
                Text(detail)
                    .font(.system(size:11)).foregroundStyle(Theme.muted)
            }.lineLimit(1).truncationMode(.middle)
            Spacer(minLength:0)
            Button {m.pinFigure(item)} label: {
                Image(systemName:"plus").frame(width:20,height:32).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(Theme.green)
        }.padding(.vertical,3).padding(.horizontal,5)
        .contentShape(Rectangle())
        .help(m.gateLabel(item.gate)+" · "+(item.map == nil ? m.label(item.x)+(item.histogram ? "" : " × "+m.label(item.y)) : pair+" · "+detail))
        .draggable("plot:"+item.sha+":"+String(j))
        .contextMenu {
            Button(m.tr("Add to Layout","加入排图")) {m.pinFigure(item)}
            Button(m.tr("Open original","打开原图")) {m.openFigure(item)}
        }
    }
    @ViewBuilder private func sample(_ i: Int) -> some View {
        let s = frame.samples[i]
        let open = expanded.contains(s.sha)
        HStack(spacing:3) {
            Button {
                if open { expanded.remove(s.sha) } else { expanded.insert(s.sha) }
            } label: {
                HStack(spacing:7) {
                    Image(systemName:open ? "chevron.down" : "chevron.right").font(.caption).frame(width:12)
                    Text(s.label).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength:0)
                }.frame(height:30).contentShape(Rectangle())
            }.buttonStyle(.plain).help(s.file)
            Button {customize = i} label: {
                Image(systemName:"slider.horizontal.3").frame(width:25,height:28).contentShape(Rectangle())
            }.buttonStyle(.plain).help(m.tr("Choose gate and channels","选择门和通道"))
            .popover(isPresented:Binding(get:{customize == i},set:{if !$0 {customize = nil}})) {
                CustomFigure(m:m,frame:frame,index:i)
            }
        }.padding(.horizontal,5).foregroundStyle(open ? Theme.green : Theme.ink)
        .background(open ? Theme.pale : Color.clear,in:RoundedRectangle(cornerRadius:6))
        if open {
            let items = m.project.gallery(i)
            ForEach(items.indices,id:\.self) { j in
                thumbnail(items[j],j)
            }
        }
    }
    private var sources: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Text(m.tr("Source plots","样本原图")).sectionHeading()
                Spacer()
                Button(m.tr("Collapse all","全部收起")) {expanded.removeAll()}
                    .buttonStyle(.plain).foregroundStyle(Theme.green).disabled(expanded.isEmpty)
            }
            Button {m.overlayDraft = Figure(m.project,m.project.selected)} label: {
                Label(m.tr("Overlay and colors…","叠图与颜色…"),systemImage:"square.2.layers.3d").frame(maxWidth:.infinity)
            }.buttonStyle(ActionStyle())
            if let runs = m.project.embeddings,!runs.isEmpty {
                Menu {
                    ForEach(runs.indices,id:\.self) { i in
                        Button("UMAP \(i+1) · "+m.gateLabel(runs[i].options.parent)+" · "+runs[i].details.count.formatted()) {m.pinMap(i)}
                    }
                } label: {Label(m.tr("Add UMAP","添加 UMAP"),systemImage:"plus")}
                .help(m.tr("Color by sample. To keep custom colors, add from UMAP.","按样本着色。保留自定义着色时请从 UMAP 页面加入。"))
            }
            SearchField(placeholder:m.tr("Find sample","搜索样本"),text:$filter)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:5) {
                        ForEach(frame.samples.indices,id:\.self) { i in
                            if filter.isEmpty || frame.samples[i].file.localizedCaseInsensitiveContains(filter) {
                                sample(i)
                            }
                        }
                    }
                }.onAppear {
                    let s = m.project.selected
                    expanded.insert(frame.samples[s].sha)
                    reader.scrollTo(s,anchor:.top)
                }
            }
        }.padding(17).workbenchRail()
    }
    private var page:LayoutPage {m.project.currentLayout}
    private func gap(_ horizontal:Bool) -> some View {
        let value = horizontal ? page.gapX : page.gapY
        return HStack {
            Text(horizontal ? m.tr("Horizontal","水平间距") : m.tr("Vertical","垂直间距")).frame(width:75,alignment:.leading)
            Slider(value:Binding(get:{value},set:{m.layoutGap($0,horizontal:horizontal)}),in:0...150,step:1)
            Text("\(Int(value)) pt").monospacedDigit().frame(width:51,alignment:.trailing)
        }
    }
    private var gridSettings:some View {
        VStack(alignment:.leading,spacing:14) {
            Stepper(m.tr("\(page.columns) per row","每行 \(page.columns) 张"),value:Binding(get:{page.columns},set:m.layoutColumns),in:1...8)
            gap(true); gap(false)
            Button(m.tr("Reset spacing","恢复默认间距")) {
                m.layoutGap(24,horizontal:true); m.layoutGap(24,horizontal:false)
            }.buttonStyle(.plain).foregroundStyle(Theme.green)
        }.padding(17).frame(width:285)
    }
    private var bar:some View {
        HStack(spacing:12) {
            PageStrip(m:m,tabs:m.project.pages.map{ PageTab(id:$0.id,name:m.layoutName($0)) },
                      selected:page.id,placeholder:"",select:m.selectLayout,
                      create:m.newLayout,rename:m.renameLayout,remove:m.deleteLayout)
            Divider().frame(height:20)
            Picker("",selection:Binding(get:{page.isFree},set:{m.layoutFree($0)})) {
                Text(m.tr("Grid","网格")).tag(false)
                Text(m.tr("Free canvas","自由画布")).tag(true)
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
            if page.isFree {
                Button(m.tr("Realign","重新对齐")) {m.layoutFree(true,reset:true)}
                    .buttonStyle(ActionStyle(plain:true))
            } else {
                Button {spacing.toggle()} label: {
                    Label(m.tr("\(page.columns) per row","每行 \(page.columns) 张"),systemImage:"slider.horizontal.3")
                }.buttonStyle(ActionStyle(plain:true)).popover(isPresented:$spacing){gridSettings}
                .help(m.tr("Plots per row and spacing","每行图数与间距"))
            }
            Menu {
                ForEach([0.8, 0.9, 1.0, 1.15, 1.3, 1.5, 1.75, 2.0],id:\.self) { scale in
                    Button { m.layoutTextScale(scale) } label: {
                        let label = "\(Int((scale*100).rounded()))%"
                        if abs(page.fontScale - scale) < 0.01 { Label(label,systemImage:"checkmark") } else { Text(label) }
                    }
                }
            } label: {
                Label(m.tr("Text \(Int((page.fontScale*100).rounded()))%","字号 \(Int((page.fontScale*100).rounded()))%"),systemImage:"textformat.size")
            }.menuStyle(.button).buttonStyle(ActionStyle(plain:true)).fixedSize()
                .help(m.tr("Text size for layout and PNG export","排图与导出图片的文字大小"))
            Button(m.tr("Export PNG","导出 PNG")) {m.savePNG(for:.layout)}
                .buttonStyle(ActionStyle(plain:true)).foregroundStyle(Theme.green).disabled(!m.readyToExport)
        }.padding(.horizontal,16).frame(height:Theme.bar)
    }
    var body: some View {
        HStack(spacing:0) {
            sources
            VStack(spacing:0) {
                bar
                Divider()
                if figures.isEmpty {
                    VStack(spacing:12) {
                        Image(systemName:"rectangle.grid.2x2").font(.system(size:30)).foregroundStyle(Theme.green)
                        Text(m.tr("Drag plots here","把图拖到这里")).font(.title3.bold())
                        Text(m.tr("Choose source plots or build an overlay on the left.","从左侧选择原图或创建叠图。")).supporting()
                    }.frame(maxWidth:.infinity,maxHeight:.infinity).contentShape(Rectangle())
                    .dropDestination(for:String.self){items,_ in drop(items.first)}
                } else {
                    LayoutCanvas(m:m,frame:frame) { item,id,position in drop(item,before:id,point:position) }
                }
                Text(page.isFree ? m.tr("Drag to move · Drag the lower-right handle to resize · Export crops unused space",
                                         "拖动图形移动 · 拖动右下角缩放 · 导出按图形范围裁切") :
                    m.tr("Drag to reorder · Double-click to open · Plots follow gate edits",
                         "拖动排序 · 双击打开 · 图形随原门更新")).supporting().padding(10)
            }.canvasPane()
        }.sheet(item:$m.propertiesDraft) { item in
            FigurePropertiesSheet(m:m,frame:frame,item:item)
        }
    }
}

struct FigureAxes: View {
    let x,y: Domain
    let xLabel,yLabel: String
    var fontScale: Double = 1.0
    var style: FigureStyle? = nil

    var body: some View {
        Canvas { context,size in
            let tickSize = CGFloat(style?.tickSize ?? (10.0 * fontScale))
            let titleSize = CGFloat(style?.axisTitleSize ?? (11.0 * fontScale))
            let showTicks = style?.showTicks ?? true
            let showGrid = style?.showGrid ?? false
            let left = 56.0 + max(0, (max(tickSize/10.0, titleSize/11.0) - 1.0) * 18.0)
            let bottom = size.height - (36.0 + max(0, (max(tickSize/10.0, titleSize/11.0) - 1.0) * 14.0))
            let end = size.width - 14.0
            let width = end-left, height = bottom-7
            guard min(width,height) > 0 else {return}
            var lines = Path()
            var grid = Path()
            lines.move(to:CGPoint(x:left,y:7))
            lines.addLine(to:CGPoint(x:left,y:bottom))
            lines.addLine(to:CGPoint(x:end,y:bottom))
            var last = -Double.infinity
            for tick in x.ticks.sorted(by:{$0.position < $1.position}) {
                let u = left + tick.position * width
                if showGrid {
                    grid.move(to:CGPoint(x:u,y:7)); grid.addLine(to:CGPoint(x:u,y:bottom))
                }
                guard showTicks else {continue}
                let title = context.resolve(Text(tick.label).font(.system(size:tickSize)).foregroundColor(Theme.ink))
                let half = title.measure(in:size).width/2
                guard u-half > last+3 else {continue}
                last = u+half
                lines.move(to:CGPoint(x:u,y:bottom)); lines.addLine(to:CGPoint(x:u,y:bottom+3))
                context.draw(title,at:CGPoint(x:min(u,size.width-half),y:bottom+4+tickSize*0.7))
            }
            last = -Double.infinity
            for tick in y.ticks.sorted(by:{$0.position > $1.position}) {
                let v = bottom - tick.position * height
                if showGrid {
                    grid.move(to:CGPoint(x:left,y:v)); grid.addLine(to:CGPoint(x:end,y:v))
                }
                guard showTicks, v-last > tickSize + 3 else {continue}
                last = v
                lines.move(to:CGPoint(x:left,y:v)); lines.addLine(to:CGPoint(x:left-3,y:v))
                context.draw(Text(tick.label).font(.system(size:tickSize)).foregroundColor(Theme.ink),
                             at:CGPoint(x:left-6,y:v),anchor:.trailing)
            }
            if showGrid {
                context.stroke(grid,with:.color(Theme.grid),style:StrokeStyle(lineWidth:0.6,dash:[3,4]))
            }
            context.stroke(lines,with:.color(Theme.ink),lineWidth:0.8)
            let font = Font.system(size:titleSize,weight:.semibold)
            let xTitle = context.resolve(Text(style?.customXLabel ?? xLabel).font(font).foregroundColor(Theme.ink))
            let yTitle = context.resolve(Text(style?.customYLabel ?? yLabel).font(font).foregroundColor(Theme.ink))
            let titleHeight = ceil(titleSize * 1.45)
            let xWidth = min(width+24,xTitle.measure(in:size).width.rounded(.up)+1)
            let yWidth = min(height+12,yTitle.measure(in:size).width.rounded(.up)+1)
            context.draw(xTitle,in:CGRect(x:left+(width-xWidth)/2,y:bottom+(showTicks ? 7+tickSize*1.25 : 8),width:xWidth,height:titleHeight))
            context.translateBy(x:0,y:bottom)
            context.rotate(by:.degrees(-90))
            context.draw(yTitle,in:CGRect(x:(height-yWidth)/2,y:0,width:yWidth,height:titleHeight))
        }.allowsHitTesting(false)
    }
}

// A custom plot is scoped to the selected tube. It does not change the main plot.
private struct CustomFigure: View {
    @ObservedObject var m: Workspace
    let frame: Frame
    let index: Int
    @Environment(\.dismiss) private var close
    @State private var gate: String
    @State private var x: String
    @State private var y: String
    @State private var style: Int
    init(m:Workspace,frame:Frame,index:Int) {
        self.m = m; self.frame = frame; self.index = index
        _gate = State(initialValue:frame.samples[index].stats.contains(where:{$0.id == m.project.focus}) ? m.project.focus : "All")
        _x = State(initialValue:m.project.x); _y = State(initialValue:m.project.y)
        _style = State(initialValue:m.project.isHistogram ? 2 : (m.project.density ? 1 : 0))
    }
    private var item: Figure {
        var doc = m.project
        doc.focus = gate; doc.x = x; doc.y = y
        doc.isHistogram = style == 2; doc.density = style == 1
        return Figure(doc,index)
    }
    var body: some View {
        VStack(spacing:10) {
            Text(frame.samples[index].label).sectionHeading().lineLimit(1)
            Picker(m.tr("Gate","门"),selection:$gate) {
                ForEach(frame.samples[index].stats) { stat in Text(m.gateLabel(stat.id)).tag(stat.id) }
            }
            Picker("",selection:$style) {
                Text(m.tr("Scatter","散点图")).tag(0)
                Text(m.tr("Density","密度图")).tag(1)
                Text(m.tr("Histogram","直方图")).tag(2)
            }.pickerStyle(.segmented).labelsHidden()
            Picker("X",selection:Binding(get:{x},set:{v in if v == y {y = x}; x = v})) {
                ForEach(frame.channels) {Text($0.label).tag($0.name)}
            }
            if style != 2 {
                Picker("Y",selection:Binding(get:{y},set:{v in if v == x {x = y}; y = v})) {
                    ForEach(frame.channels) {Text($0.label).tag($0.name)}
                }
            }
            PlotThumbnail(m:m,item:item).frame(width:166,height:166)
            Button(m.tr("Add to this page","加入当前页")) {m.pinFigure(item); close()}
                .buttonStyle(ActionStyle(primary:true)).keyboardShortcut(.defaultAction)
        }.padding(16).frame(width:280).tint(Theme.green)
    }
}
