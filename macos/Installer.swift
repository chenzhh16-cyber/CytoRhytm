import AppKit

// Finder uses points for both the icon positions and the background image.
let folder = URL(fileURLWithPath:CommandLine.arguments[1])
let width = 640, height = 360
func color(_ rgb:Int,_ alpha:CGFloat = 1) -> NSColor {
    NSColor(srgbRed:CGFloat(rgb >> 16)/255,green:CGFloat((rgb >> 8)&255)/255,
            blue:CGFloat(rgb&255)/255,alpha:alpha)
}
let ink = color(0x123E2B), green = color(0x287757)
let cells:[(CGFloat,CGFloat,CGFloat)] = [
    (6,10,2.7),(13.5,5,3.3),(22.5,6,2.4),(26,13,1.6),(5.5,19,3.4),
    (14.5,15,4.5),(22.5,21,3.5),(11,26.5,2.4),(19,27,1.5)
]
for scale in 1...2 {
    let rep = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:width*scale,pixelsHigh:height*scale,
        bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,
        bytesPerRow:0,bitsPerPixel:0)!
    rep.size = NSSize(width:width,height:height)
    NSGraphicsContext.saveGraphicsState()
    let graphics = NSGraphicsContext(bitmapImageRep:rep)!
    NSGraphicsContext.current = graphics
    NSGradient(colors:[color(0xFFFAF2),color(0xFAFBF6),color(0xEAF5F0)])!
        .draw(in:NSRect(x:0,y:0,width:width,height:height),angle:-25)
    func dot(_ x:CGFloat,_ y:CGFloat,_ r:CGFloat) {
        NSBezierPath(ovalIn:NSRect(x:x-r,y:360-y-r,width:2*r,height:2*r)).fill()
    }
    // A pair of light cell clusters leaves the drag targets clear.
    for (x,y,s) in [(CGFloat(-62),CGFloat(250),CGFloat(5.8)),(551,-69,5.3)] {
        for (i,(cx,cy,r)) in cells.enumerated() {
            color(0x469A76,0.055+CGFloat(i%3)*0.026).setFill()
            dot(x+cx*s,y+cy*s,r*s)
        }
    }
    func label(_ text:String,_ size:CGFloat,_ weight:NSFont.Weight,_ color:NSColor,_ x:CGFloat,_ y:CGFloat) {
        let attributes:[NSAttributedString.Key:Any] = [.font:NSFont.systemFont(ofSize:size,weight:weight),.foregroundColor:color]
        let bounds = text.size(withAttributes:attributes)
        text.draw(at:NSPoint(x:(x-bounds.width/2).rounded(),y:(360-y-bounds.height/2).rounded()),withAttributes:attributes)
    }
    ink.setFill()
    for (x,y,r) in cells {dot(234+x,47+y,r)}
    label("CytoRhytm",26,.semibold,ink,338,62)
    label("Drag CytoRhytm to Applications",16,.medium,color(0x476256),320,100)
    let arrow = NSBezierPath()
    arrow.lineWidth = 3.5
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    arrow.move(to:NSPoint(x:289,y:151))
    arrow.line(to:NSPoint(x:351,y:151))
    arrow.move(to:NSPoint(x:338,y:164))
    arrow.line(to:NSPoint(x:351,y:151))
    arrow.line(to:NSPoint(x:338,y:138))
    green.setStroke()
    arrow.stroke()
    graphics.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()
    let name = scale == 1 ? "Install.png" : "Install@2x.png"
    try rep.representation(using:.png,properties:[:])!.write(to:folder.appendingPathComponent(name))
}
