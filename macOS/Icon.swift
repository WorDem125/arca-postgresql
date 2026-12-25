import AppKit

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in 1...2 {
        let width = size * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes:nil, pixelsWide:width, pixelsHigh:width, bitsPerSample:8, samplesPerPixel:4, hasAlpha:true, isPlanar:false, colorSpaceName:.deviceRGB, bytesPerRow:0, bitsPerPixel:0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep:bitmap)
        NSGraphicsContext.current!.cgContext.scaleBy(x:CGFloat(width)/1024, y:CGFloat(width)/1024)
        let tile = NSBezierPath(roundedRect:NSRect(x:90,y:90,width:844,height:844), xRadius:192,yRadius:192)
        let ocean = NSColor(srgbRed:0.04,green:0.23,blue:0.66,alpha:1)
        let sky = NSColor(srgbRed:0.09,green:0.76,blue:0.96,alpha:1)
        NSGradient(starting:ocean,ending:sky)!.draw(in:tile, angle:55)
        NSColor.white.setStroke()
        let arch = NSBezierPath()
        arch.move(to:NSPoint(x:277,y:303))
        arch.line(to:NSPoint(x:277,y:517))
        arch.appendArc(withCenter:NSPoint(x:512,y:517),radius:235,startAngle:180,endAngle:0,clockwise:true)
        arch.line(to:NSPoint(x:747,y:303))
        arch.lineWidth = 105
        arch.lineCapStyle = .round
        arch.stroke()
        for y in [263,376,489] {
            NSColor.white.withAlphaComponent(CGFloat(y)/800+0.36).setFill()
            NSBezierPath(roundedRect:NSRect(x:400,y:y,width:224,height:73),xRadius:36,yRadius:36).fill()
        }
        NSGraphicsContext.current = nil
        let name = "icon_\(size)x\(size)" + (scale == 2 ? "@2x" : "") + ".png"
        try bitmap.representation(using:.png,properties:[:])!.write(to:folder.appendingPathComponent(name))
    }
}
