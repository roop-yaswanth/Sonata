import AppKit
import CoreAudio

typealias Packet = [String:Any]
func dataLine(_ obj:Any) -> Data {
    var d = (try? JSONSerialization.data(withJSONObject:obj)) ?? Data("{}".utf8)
    d.append(10)
    return d
}

/// One change notification wakes the worker, which verifies the actual current
/// device before routing. A transient unavailable device is never a selection.
final class OutputMonitor {
    private let system=AudioObjectID(kAudioObjectSystemObject)
    private var address=AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyDefaultOutputDevice,
        mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
    private var observer:AudioObjectPropertyListenerBlock?
    private var last:AudioDeviceID=0
    private var timer:Timer?
    private let changed:()->Void
    init(_ changed:@escaping ()->Void){self.changed=changed}
    func start(){
        let handler:AudioObjectPropertyListenerBlock={ [weak self] _,_ in self?.poll() }
        observer=handler
        AudioObjectAddPropertyListenerBlock(system,&address,.main,handler)
        poll()
        // A wake, HAL reset or unavailable route can coalesce notifications.
        timer=Timer.scheduledTimer(withTimeInterval:2.0,repeats:true){ [weak self] _ in self?.poll() }
    }
    private func poll(){
        var n=UInt32(MemoryLayout<AudioDeviceID>.size)
        var d:AudioDeviceID=0
        if AudioObjectGetPropertyData(system,&address,0,nil,&n,&d)==0,d != 0,d != last {
            last=d
            changed()
        }
    }
    func stop(){
        if let f=observer{ AudioObjectRemovePropertyListenerBlock(system,&address,.main,f) }
        observer=nil
        timer?.invalidate()
        timer=nil
    }
}
