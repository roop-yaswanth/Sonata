import AppKit
final class Header:NSView {
    let heading=NSTextField(labelWithString:"Sonata")
    let state=NSTextField(labelWithString:"Starting Sonata")
    let detail=NSTextField(wrappingLabelWithString:"")
    let format=NSTextField(labelWithString:"ERA 300   /   LOCAL WI-FI")
    let slider=NSSlider(value:0,minValue:0,maxValue:100,target:nil,action:nil)
    let volume=NSTextField(labelWithString:"")
    let level=NSTextField(labelWithString:"")
    var adjust:((Int)->Void)?
    var live=false, problem=false, changing=false
    var meter=0
    var dragTime=0.0
    override var isFlipped:Bool { true }
    init(){
        super.init(frame:NSRect(x:0,y:0,width:336,height:175))
        func label(_ field:NSTextField,_ x:CGFloat,_ y:CGFloat,_ width:CGFloat,_ h:CGFloat,_ font:NSFont,_ alpha:CGFloat){
            field.font=font;field.textColor=NSColor.white.withAlphaComponent(alpha)
            field.frame=NSRect(x:x,y:y,width:width,height:h)
            field.isSelectable=false;addSubview(field)
        }
        label(heading,24,16,175,24,.systemFont(ofSize:16,weight:.bold),1)
        label(format,24,46,288,17,.monospacedSystemFont(ofSize:10.8,weight:.medium),0.84)
        label(state,24,66,297,26,.systemFont(ofSize:18,weight:.semibold),1)
        state.lineBreakMode = .byTruncatingTail
        label(detail,24,94,286,64,.systemFont(ofSize:13),0.84)
        detail.maximumNumberOfLines=4
        label(level,24,160,285,19,.monospacedDigitSystemFont(ofSize:12,weight:.medium),0.87)
        label(volume,24,184,145,20,.systemFont(ofSize:12,weight:.regular),0.9)
        slider.frame=NSRect(x:163,y:180,width:149,height:26)
        slider.target=self;slider.action=#selector(dragged);slider.isContinuous=true
        slider.setAccessibilityLabel("Sonos speaker volume")
        slider.toolTip="Shares the Era 300 volume with Mac volume keys and the Sound menu."
        level.toolTip="Channels with a signal in the last two seconds. Quiet passages can show fewer active channels."
        slider.isHidden=true
        addSubview(slider)
    }
    required init?(coder:NSCoder){fatalError()}
    @objc func dragged(_ sender:NSSlider){
        changing=true;dragTime=ProcessInfo.processInfo.systemUptime
        volume.stringValue="Speaker volume  \(sender.integerValue)%"
        adjust?(sender.integerValue)
    }
    func show(_ p:Packet){
        let started=(p["phase"] as? String)=="live"
        problem=(p["phase"] as? String)=="error"
        if started != live {
            live=started
            setFrameSize(NSSize(width:336,height:live ? 222:175))
            changing=false
        }
        state.stringValue=p["title"] as? String ?? "Sonata"
        detail.stringValue=p["detail"] as? String ?? ""
        let ch=p["channels"] as? Int ?? 0, heights=p["heights"] as? Int ?? 0
        let immersive=(p["immersive"] as? Bool == true && p["spatial"] as? Bool == true)
        format.stringValue = live ? ("ERA 300   /   " + (immersive ? "DD+ JOC · IMMERSIVE" : "LOCAL DD+ JOC")) : "ERA 300   /   LOCAL WI-FI"
        format.textColor=problem ? NSColor.systemOrange : NSColor(red:0.51,green:0.92,blue:0.86,alpha:1)
        slider.isHidden = !live
        level.isHidden = !live
        volume.isHidden = !live
        if live {
            level.stringValue="\(ch)/12 channels active    ·    \(heights)/4 heights"
            let n=p["roomVolume"] as? Int ?? 0
            if !changing || n==slider.integerValue || ProcessInfo.processInfo.systemUptime-dragTime>2 {
                slider.integerValue=n;volume.stringValue="Speaker volume  \(n)%";changing=false
            }
        }
        meter=ch;needsDisplay=true
    }
    override func draw(_ dirtyRect:NSRect){
        NSGraphicsContext.saveGraphicsState()
        let box=NSBezierPath(roundedRect:bounds.insetBy(dx:8,dy:4),xRadius:14,yRadius:14)
        box.addClip()
        NSGradient(starting:NSColor(red:0.08,green:0.12,blue:0.21,alpha:1),
                   ending:NSColor(red:0.09,green:0.27,blue:0.30,alpha:1))!.draw(in:bounds,angle:325)
        for (i,height) in [5,11,18,23,13,8,17,10,5].enumerated(){
            NSColor(red:0.49,green:0.96,blue:0.85,alpha:!live || i<meter ? 0.93:0.28).setFill()
            NSBezierPath(roundedRect:NSRect(x:249+i*7,y:28-height/2,width:4,height:height),xRadius:2,yRadius:2).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}
