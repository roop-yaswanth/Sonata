import AppKit

/// Core Audio timing hint. The sender never queues extra PCM to implement sync.
final class VideoSync:NSObject {
    let entry = NSMenuItem(title:"Video Sync",action:nil,keyEquivalent:"")
    let menu = NSMenu(title:"Video Sync")
    let measured = NSMenuItem()
    let less = NSMenuItem()
    let more = NSMenuItem()
    private var presets:[NSMenuItem]=[]
    private var applied=1150
    private var enabled=false
    private let change:(Int)->Void
    private func action(_ item:NSMenuItem, _ title:String, _ ms:Int){
        item.target=self
        item.action=#selector(apply(_:))
        item.title=title
        item.tag=ms
        menu.addItem(item)
    }
    private func label(_ title:String){
        let hint=NSMenuItem(title:title,action:nil,keyEquivalent:"")
        hint.isEnabled=false
        menu.addItem(hint)
    }
    private func seconds(_ ms:Int)->String {
        return String(format:"%.2f s",Double(ms)/1000)
    }
    init(change:@escaping(Int)->Void) {
        self.change=change
        super.init()
        entry.image=NSImage(systemSymbolName:"film",accessibilityDescription:nil)
        entry.submenu=menu
        entry.toolTip="Report audio delivery time to players that support system sync."
        menu.autoenablesItems=false
        label("Adjust picture timing in compatible players")
        action(measured,"Estimate unavailable",-1)
        menu.addItem(.separator())
        action(more,"Sound is late   +50 ms",0)
        action(less,"Sound is early   −50 ms",0)
        menu.addItem(.separator())
        for n in [0,500,750,1000,1150,1250,1500,1750,2000,2500,3000] {
            let item=NSMenuItem()
            let name=n==0 ? "Off" : seconds(n)+(n==1150 ? "  ·  Default" : "")
            action(item,name,n)
            presets.append(item)
        }
        menu.addItem(.separator())
        label("If needed, reload the video after changing.")
    }
    func show(_ p:Packet) {
        let current=p["videoDelay"] as? Int
        enabled=current != nil && (p["syncSupported"] as? Bool)==true && (p["phase"] as? String) != "busy"
        entry.isEnabled=enabled
        if let value=current {applied=value}
        entry.title="Video Sync  ·  "+(current==nil ? "Unavailable" : applied==0 ? "Off" : seconds(applied))
        if let estimate=p["estimateMs"] as? Int, (1...3000).contains(estimate){
            let value=min(3000,max(10,((estimate+5)/10)*10))
            measured.title="Use speaker estimate  ·  "+seconds(value)
            measured.tag=value
            measured.isEnabled=enabled && applied != value
        } else {
            measured.title=(p["phase"] as? String)=="live" ? "Waiting for a stable speaker clock" : "Connect to estimate speaker delay"
            measured.tag = -1
            measured.isEnabled=false
        }
        less.tag=max(0,applied-50)
        more.tag=min(3000,applied+50)
        less.isEnabled=enabled && applied>0
        more.isEnabled=enabled && applied<3000
        for item in presets {item.state=item.tag==applied ? .on:.off}
    }
    @objc private func apply(_ sender:NSMenuItem){
        guard enabled, (0...3000).contains(sender.tag), sender.tag != applied else{return}
        change(sender.tag)
    }
}
