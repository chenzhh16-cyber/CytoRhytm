import SwiftUI

/// Submit only the latest drag position while the previous solve is in flight.
final class MatrixEditor: ObservableObject {
    @Published var result: MatrixPreview?
    @Published var error: String?
    @Published var running = false
    private var pending: (Project,Adjustment)?
    func show(_ doc: Project, _ matrix: Adjustment, _ bridge: Bridge) {
        if running { pending = (doc,matrix); return }
        running = true
        let token = bridge.ticket()
        bridge.queue.async {
            let next = Result { try bridge.matrix(doc,matrix,token) }
            DispatchQueue.main.async {
                self.running = false
                if let (doc,matrix) = self.pending {
                    self.pending = nil
                    self.show(doc,matrix,bridge)
                } else {
                    switch next {
                    case .success(let data): self.result = data; self.error = nil
                    case .failure(let problem): self.error = problem.localizedDescription
                    }
                }
            }
        }
    }
}

struct CompensationMenu: View {
    @ObservedObject var m:Workspace
    let sample:Sample
    private var mode:String { m.project.tubeModes?[sample.sha] ?? m.project.mode }
    private var warning:Bool {
        mode == "auto" && ["invalid", "legacy", "unscaled"].contains(sample.automatic ?? "")
    }
    var body:some View {
        if m.project.wspSource != nil || sample.matrixSource == "explicit" {
            Text(m.modeLabel(sample))
        } else {
            Menu {
                Text(sample.label)
                Picker(m.tr("Base compensation","基础补偿"),selection:Binding(get:{mode},set:{m.setTubeMode($0,for:sample)})) {
                    if !["auto","raw"].contains(m.project.mode) {
                        Text(m.tr("Project default","项目原设置")).tag(m.project.mode)
                    }
                    Text(m.tr("Automatic","自动识别")).tag("auto")
                    Text(m.tr("Skip embedded matrix","跳过文件内矩阵")).tag("raw")
                }.pickerStyle(.inline)
                Divider()
                Text(m.tr("This tube only. Gates recalculate. Residual adjustments stay active.",
                          "仅重算本管圈门，保留残余微调。"))
            } label: {
                HStack(spacing:4) {
                    Image(systemName:warning ? "exclamationmark.triangle" : "square.grid.3x3")
                    Text(m.modeLabel(sample))
                }.foregroundStyle(warning ? Color.orange : Theme.green)
            }.menuStyle(.borderlessButton).fixedSize()
                .disabled(m.importing || m.busy != nil || m.matrixDraft != nil || m.gateNaming != nil)
                .help(m.tr("Change base compensation for this tube","切换本管的基础补偿设置"))
        }
    }
}

struct CompensationView: View {
    @ObservedObject var m: Workspace
    let frame: Frame
    @StateObject private var editor = MatrixEditor()
    @State private var draft: Adjustment
    @State private var tube: Int
    @State private var gate: String
    @State private var x: Int
    @State private var y: Int
    @State private var typed = ["",""]
    @State private var overlay = false
    @State private var fine = false
    @State private var stroke: MatrixStroke?
    @State private var undo: [Adjustment] = []
    @FocusState private var typing: Int?
    private var names: [String] { draft.detectors }
    private var n: Int { names.count }
    private var current: Adjustment { m.project.residual ?? Adjustment(names) }
    private var changed: Bool { draft != current }
    private func parsed(_ index:Int) -> Double? {
        guard let value = Double(typed[index].replacingOccurrences(of:",",with:".")), value.isFinite, abs(value) <= 100000 else { return nil }
        return value/100
    }
    init(m: Workspace, frame: Frame) {
        self.m = m; self.frame = frame
        let matrix = m.project.residual ?? Adjustment(frame.channels.filter{$0.role == "signal"}.map(\.name))
        _draft = State(initialValue:m.matrixDraft ?? matrix)
        _tube = State(initialValue:m.project.selected)
        _gate = State(initialValue:m.project.focus)
        let a = matrix.detectors.firstIndex(of:m.project.x) ?? 0
        let b = matrix.detectors.firstIndex(of:m.project.y) ?? (a == 0 ? 1 : 0)
        _x = State(initialValue:a)
        _y = State(initialValue:b == a ? (a == 0 ? 1 : 0) : b)
    }

    private func preview() {
        guard n >= 2, frame.samples.indices.contains(tube) else {return}
        var doc = m.project
        doc.selected = tube; doc.focus = gate
        editor.show(doc,draft,m.bridge)
    }
    private func updateField() {
        typed = [draft.matrix[x][y],draft.matrix[y][x]].map{ String(format:"%.8g",$0*100) }
    }
    private func select(_ i: Int, _ j: Int) {
        guard i != j else { return }
        typing = nil
        x = i; y = j; updateField()
    }
    private func remember() { undo = Array((undo + [draft]).suffix(32)) }
    private func change(_ matrix: Adjustment, save: Bool = true) {
        if save && draft != matrix { remember() }
        draft = matrix; typing = nil; updateField(); preview()
    }
    private func setValue(_ value:Double, _ index:Int) {
        var next = draft
        next.matrix[index == 0 ? x : y][index == 0 ? y : x] = value
        change(next)
    }
    // A stroke owns its origin and axis. The draft, not the arrow, owns
    // the cumulative coefficient. A new stroke can start anywhere.
    private func drag(_ origin:CGPoint, _ offset:CGSize, _ i:Int, _ j:Int, small:Bool, shift:Bool) {
        if stroke == nil {
            guard max(abs(offset.height),abs(offset.width)) >= 2 else {return}
            select(i,j)
            let vertical = abs(offset.height) >= abs(offset.width)
            stroke = MatrixStroke(origin:origin,small:small,vertical:vertical,
                                  initial:vertical ? draft.matrix[i][j] : draft.matrix[j][i])
        }
        guard var active = stroke else {return}
        let distance = active.vertical ? offset.height : -offset.width
        guard distance != active.distance else {return}
        // Shift affects only new movement. Releasing it at mouse-up must
        // never multiply all the preceding fine movement by ten.
        active.change += Double(distance-active.distance) * (fine || shift ? 0.00001 : 0.0001)
        active.distance = distance
        stroke = active
        let a = active.vertical ? i : j, b = active.vertical ? j : i
        let value = abs(active.change) < 1e-12 ? active.initial : ((active.initial + active.change)*1e7).rounded()/1e7
        guard draft.matrix[a][b] != value else {return}
        draft.matrix[a][b] = value
        updateField(); preview()
    }
    private func finishDrag() {
        guard let active = stroke else {return}
        stroke = nil
        let a = active.vertical ? x : y, b = active.vertical ? y : x
        if draft.matrix[a][b] != active.initial {
            var prior = draft
            prior.matrix[a][b] = active.initial
            undo = Array((undo + [prior]).suffix(32))
        }
    }
    private func coefficient(_ index:Int) -> some View {
        let a = index == 0 ? x : y, b = index == 0 ? y : x
        let value = draft.matrix[a][b]
        let arrow = index == 0 ? (value >= 0 ? "↓" : "↑") : (value >= 0 ? "←" : "→")
        return HStack(spacing:4) {
            Text(arrow + (index == 0 ? " X→Y" : " Y→X")).fontWeight(.semibold)
                .foregroundStyle(index == 0 ? Theme.green : MatrixArrow.amber)
            TextField("0",text:$typed[index]).multilineTextAlignment(.trailing).monospacedDigit()
                .frame(minWidth:45,maxWidth:78).focused($typing,equals:index)
                .foregroundStyle(parsed(index) == nil ? Color.red : Theme.ink)
                .onSubmit {if let v = parsed(index) {setValue(v,index)}}
                .onChange(of:typed[index]) { _,_ in
                    if typing == index, let v = parsed(index), v != draft.matrix[a][b] {
                        remember(); draft.matrix[a][b] = v; preview()
                    }
                }
            Text("%")
            Button {setValue(0,index)} label: {Image(systemName:"arrow.counterclockwise")}
                .buttonStyle(.plain).help(m.tr("Zero this coefficient","当前系数归零"))
        }.font(.system(size:12))
    }
    private func label(_ name:String) -> String {
        frame.label(name,for:[frame.samples[tube]])
    }
    private func title(_ index:Int, compact:Bool = false) -> some View {
        let name = names[index]
        let marker = frame.channels.first{$0.name == name}?.marker ?? ""
        let compensated = frame.samples[tube].compensated?.contains(name) == true
        // A shared prefix and instrument suffix can hide every distinguishing
        // character in a 64 pt cell. Give the prefix its own line in headers.
        return VStack(spacing:0) {
            if compensated && !compact && !name.lowercased().hasPrefix("comp-") {
                Text("Comp-").font(.system(size:9,weight:.medium)).foregroundStyle(Theme.green)
            }
            Text(marker.isEmpty ? name : marker).font(.system(size:11.5,weight:.medium))
                .lineLimit(1).minimumScaleFactor(0.82).truncationMode(.tail).foregroundStyle(Theme.muted)
        }.help(label(name))
    }
    private func item(_ i: Int, _ j: Int, _ side: CGFloat) -> some View {
        let active = (x == i && y == j) || (x == j && y == i)
        let diagonal = i == j
        let v = draft.matrix[i][j], h = draft.matrix[j][i]
        return VStack(spacing:0) {
            ZStack {
                if let data = editor.result {
                    MatrixScatter(data:data,x:i,y:j)
                }
            }.padding(4)
            if diagonal {
                title(i,compact:true).frame(height:15)
            } else {
                HStack(spacing:3) {
                    Text((v < 0 ? "↑" : "↓")+String(format:"%.3g",abs(v)*100)).foregroundStyle(v == 0 ? Theme.muted : Theme.green)
                    Text((h < 0 ? "→" : "←")+String(format:"%.3g",abs(h)*100)).foregroundStyle(h == 0 ? Theme.muted : MatrixArrow.amber)
                }.font(.system(size:10,weight:.medium)).lineLimit(1).minimumScaleFactor(0.68)
                    .monospacedDigit().frame(height:15)
            }
        }.frame(width:side,height:side)
        .background(active ? Theme.pale : diagonal ? Theme.background : Theme.surface,in:RoundedRectangle(cornerRadius:5))
        .overlay(RoundedRectangle(cornerRadius:5).strokeBorder(active ? Theme.green : Theme.grid,lineWidth:active ? 1.6 : 1))
        .overlay {
            if x == i, y == j, let stroke, stroke.small { MatrixArrow(stroke:stroke) }
        }
        .overlay {
            if !diagonal {
                MatrixDrag(identifier:"matrix.cell.\(i).\(j)",begin:{select(i,j)},
                           move:{drag($0,$1,i,j,small:true,shift:$2)},finish:finishDrag)
            }
        }
        .help(diagonal ? label(names[i]) : label(names[i])+" × "+label(names[j]))
    }
    private var grid: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text(m.tr("Residual spillover","残余溢出矩阵")).sectionHeading()
                Text(m.tr("\(n*(n-1)/2) pairs","\(n*(n-1)/2) 对通道")).foregroundStyle(Theme.green).fontWeight(.semibold)
                Spacer()
                Button(m.tr("Reset matrix","重置矩阵")) { change(Adjustment(names)) }.buttonStyle(ActionStyle(plain:true)).disabled(draft.identity)
            }
            HStack(spacing:13) {
                Text(m.tr("Columns X · Rows Y","列 X · 行 Y")).supporting()
                Text("↕ X→Y %").foregroundStyle(Theme.green)
                Text("↔ Y→X %").foregroundStyle(MatrixArrow.amber)
                Spacer()
                Text(m.tr("Drag again to adjust · ⇧ Fine","松手保留数值，继续拖动可累加 · ⇧ 微调")).supporting()
            }.font(.system(size:12,weight:.medium))
            GeometryReader { geo in
                let side = max(64,min(126, floor(min((geo.size.width-87)/CGFloat(n),(geo.size.height-33)/CGFloat(n)))-3))
                ScrollView([.vertical,.horizontal]) {
                    LazyVStack(alignment:.leading,spacing:3,pinnedViews:[.sectionHeaders]) {
                        Section {
                            ForEach(names.indices,id:\.self) { i in
                                LazyHStack(spacing:3) {
                                    title(i).frame(width:81,alignment:.trailing)
                                    ForEach(0...i,id:\.self) { j in item(j,i,side) }
                                }.frame(height:side)
                            }
                        } header: {
                            HStack(spacing:3) {
                                Text("Y  \\  X").supporting().frame(width:81)
                                ForEach(names.indices,id:\.self) { j in title(j).frame(width:side) }
                            }.frame(height:26).background(Theme.surface)
                        }
                    }
                }
            }
        }.padding(21).canvasPane()
    }
    private var pair: some View {
        HStack(spacing:10) {
            Picker("X",selection:Binding(get:{x},set:{ select($0,$0 == y ? x : y) })) {
                ForEach(names.indices,id:\.self) { i in Text(label(names[i])).tag(i) }
            }
            Button { select(y,x) } label: { Image(systemName:"arrow.left.arrow.right") }.buttonStyle(.plain)
            Picker("Y",selection:Binding(get:{y},set:{ select($0 == x ? y : x,$0) })) {
                ForEach(names.indices,id:\.self) { i in Text(label(names[i])).tag(i) }
            }
        }
    }
    private func graph(_ data: MatrixPreview) -> some View {
        GeometryReader { geo in
            let size = max(1,min(geo.size.height-28,geo.size.width-54))
            ZStack(alignment:.topLeading) {
                MatrixScatter(data:data,x:x,y:y,large:true,overlay:overlay)
                    .overlay {
                        if let stroke, !stroke.small { MatrixArrow(stroke:stroke) }
                    }
                    .background(.white).environment(\.colorScheme,.light).border(Theme.border).contentShape(Rectangle())
                    .overlay {
                        MatrixDrag(move:{ drag($0,$1,x,y,small:false,shift:$2) },finish:finishDrag)
                    }
                    .frame(width:size,height:size)
                ForEach(data.axes[x].ticks.indices,id:\.self) { i in
                    let tick = data.axes[x].ticks[i]
                    Text(tick.label).position(x:tick.position*size,y:size+11)
                }
                ForEach(data.axes[y].ticks.indices,id:\.self) { i in
                    let tick = data.axes[y].ticks[i]
                    Text(tick.label).frame(width:46,alignment:.trailing).position(x:-29,y:(1-tick.position)*size)
                }
                if data.count == 0 {
                    Text(m.tr("Empty gate","空门")).frame(width:size,height:size)
                }
            }.font(.system(size:10)).foregroundStyle(Theme.muted)
            .frame(width:size,height:size,alignment:.topLeading).position(x:geo.size.width/2+18,y:geo.size.height/2-7)
        }
    }
    private var inspector: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Picker(m.tr("Tube","样本"),selection:$tube) {
                    ForEach(frame.samples.indices,id:\.self){ i in Text(frame.samples[i].label).tag(i) }
                }
                Picker(m.tr("Gate","门"),selection:$gate) {
                    ForEach(frame.samples[tube].stats){ s in Text(m.gateLabel(s.id)).tag(s.id) }
                }
            }
            CompensationMenu(m:m,sample:frame.samples[tube]).font(.caption)
            pair
            HStack(spacing:12) {
                coefficient(0)
                Divider().frame(height:14)
                coefficient(1)
            }
            if let data = editor.result {
                graph(data)
                let shown = zip(data.after[x],data.after[y]).filter { (0...1).contains($0.0) && (0...1).contains($0.1) }.count
                Text(m.tr("Preview \(data.count) / \(data.total) · asinh · \(data.count-shown) outside",
                          "预览 \(data.count) / \(data.total) · asinh · 图外 \(data.count-shown)")).supporting()
            } else { ProgressView().frame(maxWidth:.infinity,maxHeight:.infinity) }
            if let problem = editor.error {
                Text(m.message(problem)).foregroundStyle(.red).font(.caption)
            } else {
                HStack {
                    Text(m.tr("↓ subtract X from Y · ← subtract Y from X","↓ 从 Y 扣除 X · ← 从 X 扣除 Y")).supporting()
                    Spacer(minLength:2)
                    Toggle(m.tr("Fine","微调"),isOn:$fine)
                    Toggle(m.tr("Before","原图"),isOn:$overlay)
                }.tint(Theme.green).font(.system(size:12))
            }
            Divider()
            if m.project.cluster != nil || !m.project.cycleResults.isEmpty || m.project.embeddings?.isEmpty == false || m.project.tables?.contains(where:{$0.result != nil}) == true {
                Text(m.tr("Gate counts will update. Saved analysis results will stay unchanged.",
                          "门计数会更新，已完成的分析结果保持不变。")).font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Button { if let old = undo.popLast() { change(old,save:false) } } label: {
                    Image(systemName:"arrow.uturn.backward")
                }.buttonStyle(ActionStyle()).disabled(undo.isEmpty).help(m.tr("Undo draft edit","撤销微调"))
                Button(m.tr("Revert","还原")) { change(current) }.buttonStyle(ActionStyle()).disabled(!changed)
                Spacer()
                if editor.running { ProgressView().controlSize(.small) }
                Button(m.tr("Apply to \(frame.samples.count) tubes","应用到全部 \(frame.samples.count) 管")) {
                    m.applyMatrix(draft)
                }.buttonStyle(ActionStyle(primary:true))
                    .disabled(!changed || editor.running || editor.error != nil || parsed(0) == nil || parsed(1) == nil)
            }
        }.padding(19).frame(maxHeight:.infinity).background(Theme.background)
            .overlay(alignment:.leading){Rectangle().fill(Theme.border).frame(width:1)}
        .onChange(of:tube) { _,i in
            if !frame.samples[i].stats.contains(where:{$0.id == gate}) { gate = "All" }
            editor.result = nil; preview()
        }
        .onChange(of:gate) { _,_ in editor.result = nil; preview() }
    }
    var body: some View {
        if n < 2 {
            Text(m.tr("At least two signal channels are required.","矩阵微调至少需要两个信号通道。"))
                .frame(maxWidth:.infinity,maxHeight:.infinity).canvasPane()
        } else {
            GeometryReader { geo in
                HStack(spacing:0) {
                    grid
                    inspector.frame(width:min(533,max(388,geo.size.width*0.41)))
                }
            }.onAppear { updateField(); preview() }
            .onChange(of:draft) { _,value in m.matrixDraft = value == current ? nil : value }
        }
    }
}

private struct MatrixScatter: View {
    let data: MatrixPreview
    let x,y: Int
    var large = false, overlay = false
    var body: some View {
        Canvas { ctx,size in
            let w = size.width,h = size.height
            if x == y {
                var bins = [Int](repeating:0,count:36)
                for a in data.after[x] where (0...1).contains(a) { bins[min(35,Int(a*36))] += 1 }
                let peak = max(1,bins.max() ?? 1)
                for (i,v) in bins.enumerated() {
                    let bars = h*CGFloat(v)/CGFloat(peak)
                    ctx.fill(Path(CGRect(x:w*CGFloat(i)/36,y:h-bars,width:w/36,height:bars)),with:.color(Theme.green.opacity(0.65)))
                }
                return
            }
            var grid = Path()
            for t in data.axes[x].ticks where large || t.label == "0" {
                grid.move(to:CGPoint(x:t.position*w,y:0)); grid.addLine(to:CGPoint(x:t.position*w,y:h))
            }
            for t in data.axes[y].ticks where large || t.label == "0" {
                grid.move(to:CGPoint(x:0,y:(1-t.position)*h)); grid.addLine(to:CGPoint(x:w,y:(1-t.position)*h))
            }
            ctx.stroke(grid,with:.color(Theme.border),style:StrokeStyle(lineWidth:0.65,dash:[2,3]))
            for series in (overlay ? [data.before,data.after] : [data.after]).enumerated() {
                let xx = series.element[x], yy = series.element[y], r = large ? 1.1 : 0.62
                let color = overlay && series.offset == 0 ? Color.orange : Color(red:0.08,green:0.38,blue:0.65)
                var dots = Path()
                for i in 0..<min(data.count,large ? 4096 : 480) where (0...1).contains(xx[i]) && (0...1).contains(yy[i]) {
                    let rect = CGRect(x:Double(xx[i])*w-r,y:(1-Double(yy[i]))*h-r,width:r*2,height:r*2)
                    dots.addRect(rect)
                }
                ctx.fill(dots,with:.color(color.opacity(large ? 0.68 : 0.74)))
            }
        }.clipped()
    }
}

private struct MatrixStroke {
    let origin:CGPoint
    let small,vertical:Bool
    let initial:Double
    var distance:CGFloat = 0
    var change:Double = 0
}

private struct MatrixArrow: View {
    let stroke:MatrixStroke
    static let amber = Theme.adaptive(0xc2520a,0xffb780)
    var body:some View {
        Canvas { c,size in
            let small = stroke.small, vertical = stroke.vertical
            let delta = vertical ? stroke.distance : -stroke.distance
            let start = vertical ? stroke.origin.y : stroke.origin.x
            let limit = vertical ? size.height : size.width
            let length = min(abs(delta),delta > 0 ? limit-start : start)
            guard length > 0 else {return}
            c.translateBy(x:stroke.origin.x,y:stroke.origin.y)
            c.rotate(by:.degrees(vertical ? (delta > 0 ? 90 : -90) : (delta > 0 ? 0 : 180)))
            let head = min(length*0.55,small ? 4 : 8)
            var path = Path()
            path.move(to:.zero); path.addLine(to:CGPoint(x:length,y:0))
            path.addLine(to:CGPoint(x:length-head,y:-head*0.66))
            path.move(to:CGPoint(x:length,y:0)); path.addLine(to:CGPoint(x:length-head,y:head*0.66))
            c.stroke(path,with:.color(.white.opacity(0.96)),style:StrokeStyle(lineWidth:small ? 3.2 : 5,lineCap:.round,lineJoin:.round))
            c.stroke(path,with:.color(vertical ? Theme.green : Self.amber),style:StrokeStyle(lineWidth:small ? 1.6 : 2.6,lineCap:.round,lineJoin:.round))
        }.allowsHitTesting(false)
    }
}

// Track the first mouse-down in window coordinates. Preview updates must not
// change the drag origin, including when the window is becoming key.
private struct MatrixDrag: NSViewRepresentable {
    var identifier = "matrix.pointer"
    var begin:() -> Void = {}
    let move: (CGPoint,CGSize,Bool) -> Void
    let finish: () -> Void
    final class Surface: NSView {
        var handlers: MatrixDrag?
        var origin: (window:CGPoint,local:CGPoint)?
        override var isFlipped:Bool {true}
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds,cursor:.crosshair) }
        override func mouseDown(with event:NSEvent) {
            handlers?.finish()
            handlers?.begin()
            origin = (event.locationInWindow, convert(event.locationInWindow,from:nil))
        }
        override func mouseDragged(with event:NSEvent) {
            guard let origin else {return}
            let offset = CGSize(width:event.locationInWindow.x-origin.window.x,
                                height:origin.window.y-event.locationInWindow.y)
            handlers?.move(origin.local,offset,event.modifierFlags.contains(.shift))
        }
        override func mouseUp(with event:NSEvent) {
            mouseDragged(with:event)
            origin = nil
            handlers?.finish()
        }
    }
    func makeNSView(context:Context) -> Surface {
        Surface()
    }
    func updateNSView(_ view:Surface,context:Context) {
        view.identifier = NSUserInterfaceItemIdentifier(identifier)
        view.handlers = self
    }
}
