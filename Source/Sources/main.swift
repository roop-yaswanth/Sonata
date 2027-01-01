import AppKit
import ServiceManagement


final class Controller:NSObject,NSApplicationDelegate,NSMenuDelegate {
    let item=NSStatusBar.system.statusItem(withLength:NSStatusItem.squareLength)
    let menu=NSMenu()
    let header=Header()
    var proc:Process?
    let input=Pipe()
    let output=Pipe()
    var link=NSMenuItem(),login=NSMenuItem(),retry=NSMenuItem()
    var audioActivity:NSObjectProtocol?
    var monitor:OutputMonitor?
    func holdActivity(_ needed:Bool) {
        if needed && audioActivity==nil {
            audioActivity=ProcessInfo.processInfo.beginActivity(options:[.userInitiatedAllowingIdleSystemSleep,.latencyCritical],
                                                              reason:"Streaming audio to the selected Sonos output")
        } else if !needed, let token=audioActivity {
            ProcessInfo.processInfo.endActivity(token)
            audioActivity=nil
        }
    }
    var active=false,quitting=false
    lazy var videoSync=VideoSync { [weak self] ms in self?.send(["op":"sync","value":ms]) }
    var muteItem=NSMenuItem()
    lazy var levels=VolumeLink { [weak self] command in self?.send(command) }
    let debug=CommandLine.arguments.contains("--diagnostics")
    var source:DispatchSourceSignal?
    func row(_ title:String,_ action:Selector,_ icon:String,_ key:String="")->NSMenuItem{
        let t=NSMenuItem(title:title,action:action,keyEquivalent:key)
        t.target=self;t.image=NSImage(systemSymbolName:icon,accessibilityDescription:nil);menu.addItem(t)
        return t
    }
    func applicationDidFinishLaunching(_ notification:Notification){
        NSApp.setActivationPolicy(.accessory)
        let block=NSMenuItem();block.view=header;menu.addItem(block)
        menu.autoenablesItems=false;menu.delegate=self
        speakerItem=NSMenuItem(title:"Speaker",action:nil,keyEquivalent:"")
        speakerItem.image=NSImage(systemSymbolName:"hifispeaker",accessibilityDescription:nil)
        menu.addItem(speakerItem)
        speakerItem.isEnabled=false
        link=row("Use Sonos · 7.1.4",#selector(toggle),"speaker.wave.2")
        muteItem=row("Mute Sonos",#selector(muteSonos),"speaker.slash")
        menu.addItem(videoSync.entry)
        _=row("Open Music",#selector(openMusic),"music.note")
        retry=row("Retry connection",#selector(again),"arrow.clockwise");retry.isHidden=true
        menu.addItem(.separator())
        login=row("Open at Login",#selector(loginToggle),"sunrise")
        uninstallItem=row("Uninstall Audio Driver…",#selector(uninstallDriver),"trash")
        menu.addItem(.separator())

        _=row("About Sonata",#selector(showAbout),"info.circle")
        _=row("Quit Sonata",#selector(quit),"power","q")
        header.adjust={ [weak self] n in self?.levels.menuVolume(n) }
        item.menu=menu
        display(["title":"Starting Sonata","phase":"busy","automatic":true])
        signal(SIGPIPE,SIG_IGN);signal(SIGTERM,SIG_IGN)
        source=DispatchSource.makeSignalSource(signal:SIGTERM,queue:.main)
        source?.setEventHandler{ [weak self] in self?.quit() };source?.resume()
        prepareOutput()
    }
    func menuWillOpen(_ menu:NSMenu){
        uninstallItem.isEnabled = !settingUp && !quitting && !removing && FileManager.default.fileExists(atPath:Self.driverPath)
        login.state = SMAppService.mainApp.status == .enabled ? .on:.off
    }
    @MainActor lazy var aboutPanel=SonataAbout()
    @MainActor @objc func showAbout(){aboutPanel.show()}
    var settingUp=false
    var removing=false
    var uninstallItem=NSMenuItem()
    static let driverPath="/Library/Audio/Plug-Ins/HAL/Sonata.driver"
    func prepareOutput(){
        guard !settingUp,proc==nil else{return}
        settingUp=true
        display(["phase":"busy","title":"Checking audio driver","detail":"If prompted, approve the Sonos output. Mac audio will briefly restart."])
        DispatchQueue.global(qos:.userInitiated).async {
            let result=OutputKey.prepare()
            DispatchQueue.main.async {
                self.settingUp=false
                switch result {
                case .ready(let key): self.start(key)
                case .error(let detail):
                    self.display(["phase":"error","title":"Audio setup incomplete","detail":detail])
                    self.retry.title="Retry audio setup"
                    self.retry.isHidden=false
                }
            }
        }
    }
    func start(_ key:Data){
        retry.title="Retry connection"
        let p=Process()
        let py=OutputKey.python
        let root=Bundle.main.resourceURL!.appendingPathComponent("Bridge")
        p.executableURL=py;p.currentDirectoryURL=root
        p.arguments=["-I","-S","-u","-B",root.appendingPathComponent("engine.pyc").path]
        p.environment=["PATH":"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin","HOME":FileManager.default.homeDirectoryForCurrentUser.path,"TMPDIR":NSTemporaryDirectory()]
        p.standardInput=input;p.standardOutput=output
        p.terminationHandler={ [weak self] process in DispatchQueue.main.async {
            guard let self=self else{return}
            if self.removing {
                self.finishShutdownForRemoval(process)
            } else if self.quitting { NSApp.terminate(nil) }
            else if process.terminationStatus==3 { NSApp.terminate(nil) }
            else { self.display(["phase":"error","title":"Audio service stopped","detail":"Quit and reopen Sonata. Check the app bundle if this continues."]) }
        }}
        do {
            try p.run()
            try input.fileHandleForWriting.write(contentsOf:key)
            proc=p
        }catch{
            if p.isRunning { p.terminate() }
            display(["phase":"error","title":"Runtime unavailable","detail":"Reopen Sonata from an intact copy of the app."]);return
        }
        monitor=OutputMonitor { [weak self] in self?.levels.routeChanged(); self?.send(["op":"route"]) }
        monitor?.start()
        DispatchQueue.global(qos:.userInitiated).async { [weak self] in
            guard let reader=self?.output.fileHandleForReading else{return}
            var buffer=Data()
            while true {
                let chunk=reader.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let i=buffer.firstIndex(of:10) {
                    let raw=Data(buffer[..<i])
                    buffer.removeSubrange(...i)
                    guard let m=(try? JSONSerialization.jsonObject(with:raw)) as? Packet else { continue }
                    DispatchQueue.main.async { [weak self] in if self?.removing == false {self?.display(m)} }
                }
            }
        }
    }
    var speakerItem=NSMenuItem()
    var prompted=false
    @objc func refreshSpeakers(){send(["op":"scan"])}
    @objc func chooseSpeaker(_ sender:NSMenuItem){
        if let uid=sender.representedObject as? String {send(["op":"speaker","uid":uid])}
    }
    func showSpeakers(_ p:Packet,busy:Bool){
        speakerItem.isEnabled=false
        guard let rooms=p["speakers"] as? [[String:String]],!busy else{return}
        let selected=p["speaker"] as? String ?? ""
        let sub=NSMenu(title:"Speaker")
        sub.autoenablesItems=false
        speakerItem.title="Speaker"
        for room in rooms {
            guard let name=room["name"],let uid=room["uid"] else{continue}
            let choice=NSMenuItem(title:name,action:#selector(chooseSpeaker(_:)),keyEquivalent:"")
            choice.target=self
            choice.representedObject=uid
            if selected==uid {choice.state = .on;speakerItem.title="Speaker · "+name}
            sub.addItem(choice)
        }
        if rooms.isEmpty {sub.addItem(withTitle:"No Era 300 found",action:nil,keyEquivalent:"").isEnabled=false}
        sub.addItem(.separator())
        let refresh=sub.addItem(withTitle:"Refresh Speakers",action:#selector(refreshSpeakers),keyEquivalent:"")
        refresh.target=self
        speakerItem.submenu=sub
        speakerItem.isEnabled = !active && proc?.isRunning==true
        if !active && selected.isEmpty {link.isEnabled=false}
        if !selected.isEmpty {prompted=false}
        guard rooms.count>1,selected.isEmpty,!prompted,!active,!quitting,!removing else{return}
        prompted=true
        let alert=NSAlert()
        alert.messageText="Choose an Era 300"
        alert.informativeText="Sonata will remember this speaker. You can change it in the Speaker menu while disconnected."
        let picker=NSPopUpButton(frame:NSRect(x:0,y:0,width:275,height:28),pullsDown:false)
        for room in rooms {picker.addItem(withTitle:room["name"] ?? "Era 300")}
        alert.accessoryView=picker
        alert.addButton(withTitle:"Use Speaker")
        alert.addButton(withTitle:"Later")
        NSApp.activate(ignoringOtherApps:true)
        if alert.runModal() == .alertFirstButtonReturn,rooms.indices.contains(picker.indexOfSelectedItem),
           let uid=rooms[picker.indexOfSelectedItem]["uid"] {send(["op":"speaker","uid":uid])}
    }
    func display(_ p:Packet){
        let phase=p["phase"] as? String ?? "idle"
        active=phase=="live"
        let problem=phase=="error",busy=phase=="busy"
        holdActivity(active || busy)
        let symbol = active ? "waveform.circle.fill" : (problem ? "exclamationmark.circle" : (busy ? "ellipsis.circle" : "waveform.circle"))
        let image=NSImage(systemSymbolName:symbol,accessibilityDescription:"Sonata")
        image?.isTemplate=true
        item.button?.image=image
        item.button?.toolTip="Sonata · "+(p["title"] as? String ?? "")
        link.title=active ? "Return to Previous Output":"Use Sonos · 7.1.4"
        link.image=NSImage(systemSymbolName:active ? "stop.circle":"speaker.wave.2",accessibilityDescription:nil)
        link.isEnabled = !busy && proc?.isRunning == true
        retry.isHidden = !problem || proc?.isRunning != true
        videoSync.show(p)
        let controls=levels.synchronize(p)
        let muted=p["roomMuted"] as? Bool == true
        muteItem.isHidden = !active
        muteItem.isEnabled = controls
        muteItem.title=muted ? "Unmute Sonos":"Mute Sonos"
        muteItem.image=NSImage(systemSymbolName:muted ? "speaker.wave.2":"speaker.slash",accessibilityDescription:nil)
        var info=p
        if active && !controls {info["detail"]="Waiting for the 7.1.4 device’s volume controls."}
        if let issue=p["syncError"] as? String, !issue.isEmpty {info["detail"]=issue}
        header.slider.isEnabled=controls
        header.show(info)
        showSpeakers(p,busy:busy)
        if debug {info["controls"]=controls;try? FileHandle.standardOutput.write(contentsOf:dataLine(info))}
    }
    func send(_ obj:Packet){ if proc?.isRunning==true {try? input.fileHandleForWriting.write(contentsOf:dataLine(obj))} }
    @objc func toggle(){send(["op":active ? "disconnect":"connect"])}
    @objc func openMusic(){ NSWorkspace.shared.open(URL(fileURLWithPath:"/System/Applications/Music.app")) }
    @objc func again(){if proc==nil {prepareOutput()} else {send(["op":"retry"])}}
    @objc func muteSonos(){levels.menuMute()}
    @objc func loginToggle(){
        let service=SMAppService.mainApp
        do {
            if service.status == .enabled {try service.unregister()}
            else{try service.register();if service.status == .requiresApproval {SMAppService.openSystemSettingsLoginItems()}}
        } catch { SMAppService.openSystemSettingsLoginItems() }
    }
    @objc func uninstallDriver(){
        guard !removing,!quitting,!settingUp else{return}
        let confirm=NSAlert()
        confirm.messageText="Uninstall the Sonata audio driver?"
        confirm.informativeText="This stops Sonata playback and removes Sonos · 7.1.4 for all users of this Mac. Mac audio will briefly restart. Sonata will turn off Open at Login and quit. Opening Sonata again will offer to reinstall the driver."
        confirm.alertStyle = .warning
        confirm.addButton(withTitle:"Cancel")
        confirm.addButton(withTitle:"Uninstall").hasDestructiveAction=true
        NSApp.activate(ignoringOtherApps:true)
        guard confirm.runModal() == .alertSecondButtonReturn else{return}
        removing=true
        display(["phase":"busy","title":"Uninstalling audio driver","detail":"Approve the macOS administrator prompt to finish."])
        levels.stop()
        monitor?.stop()
        for entry in menu.items {entry.isEnabled=false}
        if let p=proc,p.isRunning {
            send(["op":"quit"])
            DispatchQueue.main.asyncAfter(deadline:.now()+25) { [weak self] in
                if p.isRunning && self?.removing==true { self?.removalResult(false) }
            }
        }else{
            proc=nil
            removeAfterStop()
        }
    }
    func finishShutdownForRemoval(_ process:Process){
        guard proc === process else{return}
        proc=nil
        guard process.terminationReason == .exit,process.terminationStatus==0 else {
            removalResult(false)
            return
        }
        removeAfterStop()
    }
    func removeAfterStop(){
        DispatchQueue.global(qos:.userInitiated).async {
            let success=OutputKey.removeDriver()
            DispatchQueue.main.async { self.removalResult(success) }
        }
    }
    func removalResult(_ success:Bool){
        guard removing else{return}
        let alert=NSAlert()
        if success {
            alert.messageText="Sonata audio driver removed"
            alert.informativeText="Sonata will quit. Open it again to reinstall the driver."
            let service=SMAppService.mainApp
            if service.status == .enabled || service.status == .requiresApproval {
                do {try service.unregister()}
                catch {alert.informativeText="Turn off Sonata in System Settings → General → Login Items to prevent setup at login."}
            }
        }else{
            alert.alertStyle = .warning
            alert.messageText="Uninstall didn’t finish"
            alert.informativeText="The driver may still be installed. Reopen Sonata to try again with administrator approval and the matching app version."
        }
        NSApp.activate(ignoringOtherApps:true)
        alert.runModal()
        removing=false
        quit()
    }
    @objc func quit(){
        guard !removing else{return}
        guard let p=proc,p.isRunning else{NSApp.terminate(nil);return}
        if quitting {return}
        quitting=true
        levels.stop()
        monitor?.stop()
        send(["op":"quit"])
        DispatchQueue.global().asyncAfter(deadline:.now()+20) { if p.isRunning {p.terminate()} }
    }
    func applicationShouldTerminate(_ sender:NSApplication)->NSApplication.TerminateReply{
        if removing {return .terminateCancel}
        guard let p=proc,p.isRunning else{return .terminateNow}
        // A system quit request enters the modal termination run loop. Avoid
        // waiting for a callback scheduled on the blocked main dispatch queue.
        quit()
        let deadline=ProcessInfo.processInfo.systemUptime + 22
        while p.isRunning && ProcessInfo.processInfo.systemUptime<deadline { usleep(50000) }
        return .terminateNow
    }
}
let app=NSApplication.shared
let controller=Controller()
app.delegate=controller
app.run()
