import AppKit
import Foundation
for size in [16,32,128,256,512] {
    for scale in 1...2 {
        let px = size*scale
        let rep=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:px,pixelsHigh:px,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        NSGraphicsContext.saveGraphicsState()
        let ctx=NSGraphicsContext(bitmapImageRep:rep)!
        NSGraphicsContext.current=ctx
        ctx.cgContext.scaleBy(x:CGFloat(px)/1024,y:CGFloat(px)/1024)
        let tile=NSBezierPath(roundedRect:NSMakeRect(70,70,884,884),xRadius:202,yRadius:202)
        tile.addClip()
        NSGradient(starting:NSColor(red:0.04,green:0.07,blue:0.16,alpha:1),ending:NSColor(red:0.07,green:0.32,blue:0.34,alpha:1))!.draw(in:tile,angle:48)
        let wave=[146,310,502,328,170,388,260,120]
        for (n,h) in wave.enumerated(){
            let offset=CGFloat(232+80*n)
            let path=NSBezierPath(roundedRect:NSMakeRect(offset-27,CGFloat(512-h/2),54,CGFloat(h)),xRadius:27,yRadius:27)
            NSGradient(starting:NSColor(red:0.23,green:0.76,blue:0.78,alpha:1),ending:NSColor(red:0.74,green:1,blue:0.87,alpha:1))!.draw(in:path,angle:90)
        }
        ctx.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        let name=".build/Sonata.iconset/icon_\(size)x\(size)"+(scale==2 ? "@2x":"")+".png"
        try rep.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:name))
    }
}
