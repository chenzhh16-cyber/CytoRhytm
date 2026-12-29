import SwiftUI

struct ComparisonChart: View {
    let data:ComparisonData
    let report:GroupComparisonResult
    let plot:String
    let palette:[String:UInt32]

    var body:some View {
        Canvas { context,size in render(&context,size) }
    }

    private func render(_ context:inout GraphicsContext, _ size:CGSize) {
        var values = data.input.groups.flatMap{$0}
        for summary in report.summaries {
            if let (a,b) = summary.interval(plot) {values += [a,b]}
        }
        guard let lo = values.min(), let hi = values.max(), size.height > 45 else {return}
        let padding = hi > lo ? (hi-lo)*0.1 : max(1,abs(lo)*0.1)
        let bottom = lo-padding, top = hi+padding
        let height = Double(size.height)-42, left = 74.0
        let step = (Double(size.width)-left)/Double(data.selected.count)
        func x(_ i:Int) -> Double {left + step*(Double(i)+0.5)}
        func y(_ v:Double) -> Double {10 + height*(top-v)/(top-bottom)}
        func line(_ a:Double,_ b:Double,_ c:Double,_ d:Double,_ color:Color,_ width:Double = 1) {
            var path = Path()
            path.move(to:CGPoint(x:a,y:b))
            path.addLine(to:CGPoint(x:c,y:d))
            context.stroke(path,with:.color(color),lineWidth:width)
        }
        for tick in 0...4 {
            let v = bottom + (top-bottom)*Double(tick)/4
            line(left,y(v),Double(size.width),y(v),Theme.grid)
            context.draw(Text(comparisonNumber(v)).font(.caption.monospacedDigit()).foregroundColor(Theme.muted),
                         at:CGPoint(x:left-6,y:y(v)),anchor:.trailing)
        }
        for (i,group) in data.points.enumerated() {
            let name = data.selected[i]
            let color = Color(plotRGB:palette[name] ?? 0x008874)
            let center = x(i), s = report.summaries[i]
            let label = context.resolve(Text(name).font(.system(size:12,weight:.medium)).foregroundColor(Theme.ink))
            let width = min(step-8, ceil(label.measure(in:CGSize(width:step,height:17)).width)+1)
            context.draw(label,in:CGRect(x:center-width/2,y:height+17,width:width,height:17))
            if plot == "box", let median = s.median, let q1 = s.q1, let q3 = s.q3,
               let lower = s.lower, let upper = s.upper {
                line(center,y(lower),center,y(q1),color)
                line(center,y(q3),center,y(upper),color)
                for v in [lower,upper] {line(center-9,y(v),center+9,y(v),color)}
                let rect = Path(CGRect(x:center-24,y:y(q3),width:48,height:y(q1)-y(q3)))
                context.fill(rect,with:.color(color.opacity(0.12)))
                context.stroke(rect,with:.color(color),lineWidth:1.3)
                line(center-24,y(median),center+24,y(median),color,2)
            }
            for (j,point) in group.enumerated() {
                let jitter = group.count == 1 ? 0 : Double((j*17+11)%29-14)*1.25
                let px = center+jitter, py = y(point.value)
                if data.input.paired && i > 0 && plot != "box" {
                    line(x(i-1)+jitter,y(data.points[i-1][j].value),px,py,Theme.muted.opacity(0.32))
                }
                let dot = Path(ellipseIn:CGRect(x:px-3.5,y:py-3.5,width:7,height:7))
                context.fill(dot,with:.color(color.opacity(0.82)))
                context.stroke(dot,with:.color(.white),lineWidth:0.7)
            }
            if plot != "box", let mean = s.mean {
                if let (a,b) = s.interval(plot) {
                    line(center,y(a),center,y(b),Theme.ink,1.4)
                    for v in [a,b] {line(center-9,y(v),center+9,y(v),Theme.ink,1.4)}
                }
                line(center-23,y(mean),center+23,y(mean),Theme.ink,2)
            }
        }
    }
}
