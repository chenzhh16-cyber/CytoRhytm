import SwiftUI

// Layout coordinates are in print points. Window size only changes preview zoom.
extension LayoutPage {
    var gridPositions:[String:FigurePosition] {
        var result = [String:FigurePosition]()
        var y = 0.0, height = 0.0
        for (i,item) in figures.enumerated() {
            if i > 0 && i % columns == 0 {y += height+gapY; height = 0}
            let x = Double(i % columns)*(Figure.panelWidth+gapX)
            result[item.id.uuidString] = FigurePosition(x:x,y:y)
            height = max(height,item.panelHeight)
        }
        return result
    }
    var locations:[String:FigurePosition] {
        isFree ? (positions ?? gridPositions) : gridPositions
    }
    var contentBounds:CGRect {
        let points = locations
        var bounds = CGRect.null
        for item in figures {
            guard let p = points[item.id.uuidString] else {continue}
            bounds = bounds.union(CGRect(x:p.x,y:p.y,width:Figure.panelWidth*p.scale,height:item.panelHeight*p.scale))
        }
        return bounds.isNull ? .zero : bounds
    }
    var canvasSize:CGSize {contentBounds.size}
    mutating func preparePositions(reset:Bool) {
        var points = gridPositions
        if !reset {points.merge(positions ?? [:]){_,old in old}}
        positions = points
    }
    mutating func placeNew(_ item:Figure,at point:CGPoint?) {
        if positions == nil {positions = [:]}
        var position = gridPositions[item.id.uuidString]!
        if let point {
            position.x = min(FigurePosition.maximum,max(0,point.x-Figure.panelWidth/2))
            position.y = min(FigurePosition.maximum,max(0,point.y-item.panelHeight/2))
        } else {
            let rect = CGRect(x:position.x,y:position.y,width:Figure.panelWidth,height:item.panelHeight)
            for other in figures where other.id != item.id {
                guard let p = positions?[other.id.uuidString] else {continue}
                if rect.intersects(CGRect(x:p.x,y:p.y,width:Figure.panelWidth*p.scale,height:other.panelHeight*p.scale)) {
                    position.x = 0; position.y = contentBounds.maxY + gapY
                    break
                }
            }
        }
        positions?[item.id.uuidString] = position
    }
}

private struct ScaledPanel:View {
    @ObservedObject var m:Workspace
    let frame:Frame, item:Figure, scale:Double
    var body:some View {
        FigurePanel(m:m,frame:frame,item:item)
            .frame(width:Figure.panelWidth,height:item.panelHeight,alignment:.topLeading)
            .scaleEffect(scale,anchor:.topLeading)
            .frame(width:Figure.panelWidth*scale,height:item.panelHeight*scale,alignment:.topLeading)
    }
}

struct LayoutPrint: View {
    @ObservedObject var m:Workspace
    let frame:Frame
    var body:some View {
        let page = m.project.currentLayout, bounds = page.contentBounds, points = page.locations
        ZStack(alignment:.topLeading) {
            Color.white
            ForEach(page.figures) { item in
                if let p = points[item.id.uuidString] {
                    ScaledPanel(m:m,frame:frame,item:item,scale:p.scale)
                        .offset(x:p.x-bounds.minX,y:p.y-bounds.minY)
                }
            }
        }.frame(width:bounds.width,height:bounds.height)
    }
}

struct LayoutCanvas:View {
    @ObservedObject var m:Workspace
    let frame:Frame
    let drop:(String?,UUID?,CGPoint?)->Bool
    @State private var active:UUID?
    @State private var moving:FigurePosition?
    @State private var hovered:UUID?
    private var page:LayoutPage {m.project.currentLayout}
    private func drag(_ id:UUID,_ start:FigurePosition,_ zoom:Double,resize:Bool) -> some Gesture {
        func position(_ gesture:DragGesture.Value) -> FigurePosition {
            var p = start
            let dx = gesture.translation.width/zoom, dy = gesture.translation.height/zoom
            if resize {
                let delta = abs(dx) > abs(dy) ? dx : dy
                p.scale = min(3,max(0.35,start.scale+delta/Figure.panelWidth))
            } else {
                p.x = max(0,min(FigurePosition.maximum,start.x+dx)); p.y = max(0,min(FigurePosition.maximum,start.y+dy))
            }
            return p
        }
        return DragGesture(minimumDistance:3,coordinateSpace:.global)
            .onChanged { gesture in
                active = id; moving = position(gesture)
            }.onEnded { gesture in
                m.layoutPosition(id,position(gesture))
                active = nil; moving = nil
            }
    }
    private func actions(_ item:Figure) -> some View {
        HStack(spacing:3) {
            Button {m.propertiesDraft = item} label: {Image(systemName:"slider.horizontal.3").barIcon(13)}
                .help(m.tr("Graph properties","图形属性"))
            if item.map == nil {
                Button {m.overlayDraft = item} label: {Image(systemName:"paintpalette").barIcon(13)}
                    .help(m.tr("Overlay and colors","叠图与颜色"))
            }
            Button {m.unpin(item.id)} label: {Image(systemName:"xmark").barIcon(12)}
                .help(m.tr("Remove from Layout","移出排图"))
        }.buttonStyle(.plain).foregroundStyle(Theme.muted).background(.white,in:RoundedRectangle(cornerRadius:7))
    }
    @ViewBuilder private func figure(_ item:Figure,at start:FigurePosition,zoom:Double) -> some View {
        let p = item.id == active ? (moving ?? start) : start
        let panel = ScaledPanel(m:m,frame:frame,item:item,scale:p.scale*zoom)
            .contentShape(Rectangle()).onTapGesture(count:2){m.openFigure(item)}
            .contextMenu {
                Button(m.tr("Properties…","图形属性…")) {m.propertiesDraft = item}
                if item.map == nil { Button(m.tr("Overlay and colors…","叠图与颜色…")) {m.overlayDraft = item} }
                if item.overlay == nil {
                    Button(m.tr("Open original","打开原图")) {m.openFigure(item)}
                        .disabled(item.map == nil && item.source(m.project) == nil)
                }
                Divider()
                Button(m.tr("Remove from Layout","移出排图")) {m.unpin(item.id)}
            }
            .overlay(alignment:.topTrailing) {
                if hovered == item.id && active == nil {actions(item)}
            }.onHover { over in
                if over {hovered = item.id} else if hovered == item.id {hovered = nil}
            }
        if page.isFree {
            panel.gesture(drag(item.id,start,zoom,resize:false))
                .overlay {RoundedRectangle(cornerRadius:4).strokeBorder(hovered == item.id || active == item.id ? Theme.green : Theme.grid).allowsHitTesting(false)}
                .overlay(alignment:.bottomTrailing) {
                    Image(systemName:"arrow.down.right.and.arrow.up.left").font(.system(size:11,weight:.medium))
                        .foregroundStyle(Theme.green).frame(width:24,height:24).contentShape(Rectangle())
                        .gesture(drag(item.id,start,zoom,resize:true))
                }.offset(x:p.x*zoom,y:p.y*zoom)
        } else {
            panel.draggable(item.id.uuidString)
                .dropDestination(for:String.self){items,_ in drop(items.first,item.id,nil)}
                .offset(x:p.x*zoom,y:p.y*zoom)
        }
    }
    var body:some View {
        GeometryReader { proxy in
            let area = page.contentBounds, positions = page.locations
            let width = max(1,proxy.size.width-40)
            let zoom = page.isFree ? 0.74 : min(1.15,max(0.45,width/max(1,area.width)))
            let extra = page.isFree ? 320.0 : 0
            ScrollView([.horizontal,.vertical]) {
                ZStack(alignment:.topLeading) {
                    Color.white
                    ForEach(page.figures) {item in
                        if let p = positions[item.id.uuidString] {figure(item,at:p,zoom:zoom)}
                    }
                }.frame(width:max(width,area.maxX*zoom+extra),height:max(proxy.size.height-40,area.maxY*zoom+extra))
                .environment(\.colorScheme,.light)
                .dropDestination(for:String.self) {items,p in
                    drop(items.first,nil,page.isFree ? CGPoint(x:p.x/zoom,y:p.y/zoom) : nil)
                }.padding(20)
            }.id(page.id.uuidString+String(page.isFree))
        }
    }
}
