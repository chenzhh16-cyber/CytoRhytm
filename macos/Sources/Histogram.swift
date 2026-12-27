import SwiftUI

extension HistogramMode {
    func title(_ m:Workspace) -> String {
        switch self {
        case .count:return m.tr("Count","事件数")
        case .modal:return m.tr("Modal · % of peak","Modal · 峰值归一 %")
        case .percent:return m.tr("% of events","占群体事件 %")
        }
    }
    func hint(_ m:Workspace) -> String {
        switch self {
        case .count:return m.tr("Number of events per bin.","每个区间中的事件数。")
        case .modal:return m.tr("The tallest visible bin of each curve is 100%.","每条曲线各自的最高可见峰为 100%。")
        case .percent:return m.tr("Bin count divided by all events in that population.","每个区间的事件数除以该群体总事件数，包含视野外事件。")
        }
    }
    func values(_ bins:[Int],total:Int) -> [Double] {
        let scale:Double
        switch self {
        case .count:scale = 1
        case .modal:scale = 100/Double(max(1,bins.max() ?? 0))
        case .percent:scale = 100/Double(max(1,total))
        }
        return bins.map{Double($0)*scale}
    }
    func axis(peak:Double) -> Domain {
        let target = max(self == .count ? 1 : 0.000001,peak/5)
        let base = pow(10.0,floor(log10(target)))
        let factor = [1.0,2,2.5,5,10].first { $0*base >= target } ?? 10
        let step = self == .modal ? 20 : self == .count ? ceil(factor*base) : factor*base
        let divisions = self == .modal ? 5 : max(2,Int(ceil(peak*1.04/step)))
        let ceiling = self == .modal ? 104 : step * Double(divisions)
        let ticks = (0...divisions).map { i in
            let value = Double(i)*step
            return Tick(label:self == .count ? Int(value).formatted() : String(format:"%g",value),position:value/ceiling)
        }
        return Domain(low:0,high:ceiling,minimum:0,maximum:ceiling,ticks:ticks)
    }
}

// Counts remain unmodified. All traces of an overlay use the same displayed axis.
struct HistogramSeries {
    let bins: [Int]
    let values:[Double]
    let mode:HistogramMode
    let axis:Domain
    init(_ bins:[Int],mode:HistogramMode = .count,total:Int? = nil,axis:Domain? = nil) {
        self.bins = bins; self.mode = mode
        values = mode.values(bins,total:total ?? bins.reduce(0,+))
        self.axis = axis ?? mode.axis(peak:values.max() ?? 0)
    }
    func path(_ size: CGSize) -> Path {
        var line = Path()
        let width = size.width / CGFloat(bins.count)
        line.move(to:CGPoint(x:0,y:size.height))
        for (i,value) in values.enumerated() {
            let y = size.height*(1-value/axis.high)
            line.addLine(to:CGPoint(x:CGFloat(i)*width,y:y))
            line.addLine(to:CGPoint(x:CGFloat(i+1)*width,y:y))
        }
        line.addLine(to:CGPoint(x:size.width,y:size.height))
        return line
    }
}

struct HistogramPlot: View {
    let series: HistogramSeries
    var hover: CGPoint?
    var miniature = false
    var color = Theme.green
    var fill = true
    var body: some View {
        Canvas { ctx,size in
            let trace = series.path(size)
            if fill {
                let shades = Gradient(colors:[color.opacity(0.45),color.opacity(0.10)])
                ctx.fill(trace,with:.linearGradient(shades,startPoint:.zero,endPoint:CGPoint(x:0,y:size.height)))
            }
            ctx.stroke(trace,with:.color(color),style:StrokeStyle(lineWidth:miniature ? 1.35 : 1.7,lineJoin:.round))
            guard let hover, !miniature, !series.bins.isEmpty else { return }
            let index = min(series.bins.count-1, max(0, Int(hover.x/size.width*CGFloat(series.bins.count))))
            let x = (CGFloat(index)+0.5)*size.width/CGFloat(series.bins.count)
            let value = series.values[index]
            let y = size.height*(1-value/series.axis.high)
            var guide = Path()
            guide.move(to:CGPoint(x:x,y:0)); guide.addLine(to:CGPoint(x:x,y:size.height))
            ctx.stroke(guide,with:.color(color.opacity(0.6)),style:StrokeStyle(lineWidth:1,dash:[3,3]))
            ctx.fill(Path(ellipseIn:CGRect(x:x-3,y:y-3,width:6,height:6)),with:.color(color))
            let text = series.bins[index].formatted() + (series.mode == .count ? "" : " · "+percent(value))
            let label = ctx.resolve(Text(text).font(.system(size:11.5,weight:.medium)).monospacedDigit().foregroundColor(.white))
            let width = label.measure(in:size).width+14
            let left = min(size.width-width-4,max(4,x-width/2))
            let rect = CGRect(x:left,y:max(5,y-29),width:width,height:21)
            ctx.fill(Path(roundedRect:rect,cornerRadius:5),with:.color(Theme.ink))
            ctx.draw(label,at:CGPoint(x:rect.midX,y:rect.midY))
        }
    }
}
