import SwiftUI

extension Workspace {
    func acquisition(_ doc:Project,channel:String) async throws -> AcquisitionProfile {
        let token = bridge.ticket()
        return try await withCheckedThrowingContinuation { continuation in
            let work = DispatchWorkItem {
                continuation.resume(with:Result{try self.bridge.acquisition(doc,channel:channel,token:token)})
            }
            bridge.queue.async(execute:work)
        }
    }
}

private struct AcquisitionDrag:NSViewRepresentable {
    var select:(Double,Double)->Void
    final class Surface:NSView {
        var select:((Double,Double)->Void)?
        private var origin:Double?
        override func acceptsFirstMouse(for event:NSEvent?)->Bool {true}
        override func resetCursorRects() {addCursorRect(bounds,cursor:.crosshair)}
        private func x(_ event:NSEvent)->Double {convert(event.locationInWindow,from:nil).x}
        override func mouseDown(with event:NSEvent) {origin = x(event)}
        override func mouseDragged(with event:NSEvent) {
            guard let origin, bounds.width > 0, abs(x(event)-origin) >= 1 else {return}
            func fraction(_ v:Double)->Double {min(1,max(0,v/bounds.width))}
            select?(fraction(min(origin,x(event))),fraction(max(origin,x(event))))
        }
        override func mouseUp(with event:NSEvent) {mouseDragged(with:event);origin = nil}
    }
    func makeNSView(context:Context)->Surface {
        let view = Surface()
        view.identifier = NSUserInterfaceItemIdentifier("acquisition.pointer")
        return view
    }
    func updateNSView(_ view:Surface, context:Context) {view.select = select}
}

struct CleaningDialog:View {
    @ObservedObject var m:Workspace
    let frame:Frame
    let sample:Sample
    @Environment(\.dismiss) private var dismiss
    @State private var channel:String
    @State private var profile:AcquisitionProfile?
    @State private var ranges:[[Double]]
    @State private var start = ""
    @State private var end = ""
    @State private var error:String?
    init(m:Workspace,frame:Frame) {
        self.m = m;self.frame = frame
        let tube = frame.samples[m.project.selected]
        sample = tube
        _ranges = State(initialValue:m.project.exclusions?[tube.sha]?.intervals ?? [])
        let target = frame.channels.first{$0.role == "fsc"} ?? frame.channels.first{$0.role != "time"}
        _channel = State(initialValue:target?.name ?? frame.x)
    }
    private func format(_ v:Double) -> String {String(format:"%.8g",v)}
    private func axis(_ p:AcquisitionProfile)->String {
        guard let clock = p.channel else {return m.tr("Event number · no Time channel","事件序号 · 样本无 Time 通道")}
        return clock+" ("+p.unit+")"
    }
    private func proposed(_ p:AcquisitionProfile)->[Double]? {
        guard let a = Double(start),let b = Double(end),a.isFinite,b.isFinite,a <= b,b >= p.low,a <= p.high else {return nil}
        return [max(p.low,a),min(p.high,b)]
    }
    private func merge(_ input:[[Double]])->[[Double]] {
        var result = [[Double]]()
        for bounds in input.sorted(by:{$0[0] < $1[0]}) {
            if let last = result.last,last[1] >= bounds[0] {
                result[result.count-1][1] = max(last[1],bounds[1])
            } else {result.append(bounds)}
        }
        return result
    }
    private func chart(_ p:AcquisitionProfile) -> some View {
        let traces = p.trace.flatMap{$0}
        let low = traces.min() ?? 0, high = traces.max() ?? 1
        let peak = Double(max(1,p.counts.max() ?? 0))
        return VStack(alignment:.leading,spacing:5) {
            HStack {
                Text(m.tr("Event count per interval","每个区间的事件数")).sectionHeading()
                Spacer()
                Text(m.tr("Peak ","最高 ")+Int(peak).formatted()).supporting()
            }
            ZStack {
                Canvas { ctx,size in
                    let width = size.width / CGFloat(p.counts.count)
                    for (i,count) in p.counts.enumerated() {
                        let x = CGFloat(i)*width, h = 57*Double(count)/peak
                        ctx.fill(Path(CGRect(x:x,y:61-h,width:max(1,width-0.4),height:h)),with:.color(Theme.green.opacity(0.70)))
                    }
                    let subtitle = m.label(channel) + m.tr("  ·  Median and P10–P90","  ·  中位数与 P10–P90")
                    ctx.draw(Text(subtitle).font(.system(size:12,weight:.medium)).foregroundColor(Theme.muted),at:CGPoint(x:0,y:80),anchor:.leading)
                    var line = Path(), previous = false
                    func y(_ v:Double)->CGFloat {high > low ? 198-(v-low)/(high-low)*97 : 148}
                    for (i,row) in p.trace.enumerated() {
                        guard row.count == 3 else {previous = false;continue}
                        let x = CGFloat(i)*width
                        ctx.fill(Path(CGRect(x:x,y:y(row[2]),width:width+0.2,height:max(1,y(row[0])-y(row[2])))),with:.color(Theme.green.opacity(0.14)))
                        let center = CGPoint(x:x+width/2,y:y(row[1]))
                        if previous {line.addLine(to:center)} else {line.move(to:center)}
                        previous = true
                    }
                    ctx.stroke(line,with:.color(Theme.green),lineWidth:1.6)
                    func band(_ pair:[Double],_ color:Color) {
                        let span = max(1e-12,p.high-p.low)
                        let x = size.width*(pair[0]-p.low)/span
                        let length = max(1,size.width*(pair[1]-pair[0])/span)
                        for (top,h) in [(0.0,62.0),(95.0,107.0)] {
                            let box = Path(CGRect(x:x,y:top,width:length,height:h))
                            ctx.fill(box,with:.color(color.opacity(0.23)))
                            ctx.stroke(box,with:.color(color.opacity(0.7)),lineWidth:1)
                        }
                    }
                    for pair in ranges {band(pair,.red)}
                    if let current = proposed(p) {band(current,.orange)}
                    for j in 0...4 {
                        let f = Double(j)/4
                        ctx.draw(Text(format(p.low+f*(p.high-p.low))).font(.system(size:11)).foregroundColor(Theme.muted),
                                 at:CGPoint(x:size.width*f,y:215),anchor:j == 0 ? .leading : j == 4 ? .trailing : .center)
                    }
                }
                AcquisitionDrag { a,b in
                    start = format(p.low+a*(p.high-p.low))
                    end = format(p.low+b*(p.high-p.low))
                }
            }.frame(height:225)
            Text(axis(p)).frame(maxWidth:.infinity).fontWeight(.medium)
        }
    }
    private func intervals(_ p:AcquisitionProfile) -> some View {
        let current = proposed(p)
        let total = ranges.map(p.hits).reduce(0,+)
        let next = merge(ranges+(current.map{[$0]} ?? []))
        let added = next.map(p.hits).reduce(0,+)-total
        return VStack(alignment:.leading,spacing:10) {
            HStack {
                Text(m.tr("From","从"))
                TextField("0",text:$start).frame(width:96)
                Text(m.tr("to","至"))
                TextField("—",text:$end).frame(width:96)
                Button(m.tr("Exclude interval","排除此段")) {ranges = next;start = "";end = ""}
                    .disabled(added == 0 || added+total >= p.count)
                if !start.isEmpty || !end.isEmpty {
                    Button {start = "";end = ""} label:{Image(systemName:"xmark.circle")}.buttonStyle(.plain)
                    Text(added+total == p.count ? m.tr("Keep at least one event","需保留事件") :
                         m.tr("\(added.formatted()) new exclusions","另排除 \(added.formatted()) 个")).supporting()
                }
                Spacer()
                Button(m.tr("Restore all","全部恢复")) {ranges = [];start = "";end = ""}.disabled(ranges.isEmpty && start.isEmpty && end.isEmpty)
            }
            ScrollView(.horizontal) {
                HStack {
                    ForEach(ranges.indices,id:\.self) { i in
                        let pair = ranges[i]
                        Button {ranges.remove(at:i)} label: {
                            HStack {
                                Text(format(pair[0])+" – "+format(pair[1])+"  ·  "+p.hits(pair).formatted())
                                Image(systemName:"xmark")
                            }.padding(.horizontal,8).frame(height:26).background(Theme.background,in:RoundedRectangle(cornerRadius:6))
                        }.buttonStyle(.plain).help(m.tr("Restore this interval","恢复此段"))
                    }
                    if ranges.isEmpty {Text(m.tr("Drag across either plot, then click Exclude interval.","在任一图上横向拖选异常时段，再点「排除此段」。")).supporting().frame(height:26)}
                }
            }.frame(height:34)
            Divider()
            HStack {
                Text(m.tr("Raw \(p.count.formatted())   ·   Exclude \(total.formatted())   ·   Keep \((p.count-total).formatted())",
                          "原始 \(p.count.formatted())   ·   排除 \(total.formatted())   ·   保留 \((p.count-total).formatted())"))
                    .monospacedDigit().fontWeight(.medium)
                Spacer()
                cancel
                Button(m.tr("Apply to this tube","应用到本管")) {
                    dismiss()
                    m.applyCleaning(sample.sha,filter:AcquisitionFilter(channel:p.channel,intervals:ranges))
                }.keyboardShortcut(.defaultAction)
                    .disabled(!start.isEmpty || !end.isEmpty || ranges == (m.project.exclusions?[sample.sha]?.intervals ?? []))
            }
        }
    }
    private var cancel:some View {Button(m.tr("Cancel","取消")) {dismiss()}.keyboardShortcut(.cancelAction)}
    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text(m.tr("Data cleaning","数据清洗")).font(.title3.bold())
                Text(sample.label).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Spacer()
                Picker(m.tr("Signal","观察通道"),selection:$channel) {
                    ForEach(frame.channels.filter{$0.role != "time"}) {Text($0.label).tag($0.name)}
                }.frame(width:235)
            }
            Text(m.tr("Review the entire acquisition. Excluded events leave all gates in this tube. The original FCS stays intact.",
                      "这里显示本管全部原始事件。排除区间会影响本管所有门，可随时恢复，原始 FCS 保持不变。")).supporting()
            Divider()
            if let p = profile {
                chart(p)
                if p.reversed {
                    Text(m.tr("Time resets in this tube. An interval affects every occurrence of that time.","该管时间有回退，选定时段会排除所有重复出现的时间。")).foregroundStyle(.orange)
                }
                intervals(p)
            } else {
                HStack { if let error {Text(error)} else {ProgressView()}; Spacer();cancel }.frame(height:345)
            }
        }.padding(22).frame(width:748).background(Theme.surface).tint(Theme.green)
        .task(id:channel) {
            error = nil
            profile = nil
            do {
                let value = try await m.acquisition(m.project,channel:channel)
                try Task.checkCancellation()
                profile = value
            } catch {
                if !Task.isCancelled {profile = nil;self.error = m.message(error.localizedDescription)}
            }
        }
    }
}
