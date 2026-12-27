import AppKit

// Draw the workbench's cell mark at each native size, including Retina.
let output = URL(fileURLWithPath:CommandLine.arguments[1])
let iconset = output.deletingPathExtension().appendingPathExtension("iconset")
try FileManager.default.createDirectory(at:iconset, withIntermediateDirectories:true)
let cells: [(CGFloat, CGFloat, CGFloat)] = [
    (6,10,2.7), (13.5,5,3.3), (22.5,6,2.4), (26,13,1.6),
    (5.5,19,3.4), (14.5,15,4.5), (22.5,21,3.5), (11,26.5,2.4), (19,27,1.5)
]
func tint(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor {
    NSColor(deviceRed:r/255, green:g/255, blue:b/255, alpha:1)
}
for size in [16,32,128,256,512] {
    for scale in 1...2 {
        let side = size * scale
        let rep = NSBitmapImageRep(bitmapDataPlanes:nil, pixelsWide:side, pixelsHigh:side,
            bitsPerSample:8, samplesPerPixel:4, hasAlpha:true, isPlanar:false,
            colorSpaceName:.deviceRGB, bytesPerRow:0, bitsPerPixel:0)!
        NSGraphicsContext.saveGraphicsState()
        let graphics = NSGraphicsContext(bitmapImageRep:rep)!
        NSGraphicsContext.current = graphics
        let ctx = graphics.cgContext
        ctx.scaleBy(x:CGFloat(side)/1024,y:CGFloat(side)/1024)
        // Match LabRhytm's full-bleed ivory tile and dark, flat mark.
        tint(255,249,240).setFill()
        NSBezierPath(rect:NSRect(x:0,y:0,width:1024,height:1024)).fill()
        tint(3,62,23).setFill()
        let spacing: CGFloat = size <= 32 ? 20.5 : 18
        for (x,y,r) in cells {
            let cx = 512+(x-14.85)*spacing, cy = 512-(y-15.3)*spacing
            let radius = max(r*spacing, 0.72*1024/CGFloat(side))
            let rect = NSRect(x:cx-radius,y:cy-radius,width:2*radius,height:2*radius)
            NSBezierPath(ovalIn:rect).fill()
        }
        graphics.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(size)x\(size)" + (scale == 2 ? "@2x" : "") + ".png"
        try rep.representation(using:.png, properties:[:])!.write(to:iconset.appendingPathComponent(name))
    }
}
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath:"/usr/bin/iconutil")
iconutil.arguments = ["-c","icns",iconset.path,"-o",output.path]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else { exit(1) }
try FileManager.default.removeItem(at:iconset)
