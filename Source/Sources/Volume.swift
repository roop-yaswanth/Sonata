import AppKit
import CoreAudio
import AudioToolbox

/// A volume control on Sonata is a remote knob. Never change the PCM samples.
/// Every binding begins with the actual room state, never a saved HAL level.
final class VolumeLink {
    private struct Level: Equatable {
        var percent: Int
        var muted: Bool
    }
    private let system = AudioObjectID(kAudioObjectSystemObject)
    private let send: (Packet) -> Void
    private var device: AudioObjectID = 0
    private var session = 0
    private var revision = 0
    private var target: Level?
    private var observed: Level?
    private var volume = AudioObjectPropertyAddress(mSelector:kAudioDevicePropertyVolumeScalar,mScope:kAudioObjectPropertyScopeOutput,mElement:0)
    private var mute = AudioObjectPropertyAddress(mSelector:kAudioDevicePropertyMute,mScope:kAudioObjectPropertyScopeOutput,mElement:0)
    private var listener: AudioObjectPropertyListenerBlock?
    private var flush: DispatchWorkItem?
    private var stagedVolume: Int?
    private var stagedMute: Bool?
    private var waitingUntil: TimeInterval=0
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    init(send: @escaping (Packet) -> Void) { self.send=send }

    private func output() -> AudioObjectID {
        var property=AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyDefaultOutputDevice,mScope:kAudioObjectPropertyScopeGlobal,mElement:0)
        var d=AudioObjectID(0), size=UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system,&property,0,nil,&size,&d)==noErr,d != 0 else{return 0}
        property.mSelector=kAudioDevicePropertyDeviceUID
        var uid:Unmanaged<CFString>?
        size=UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(d,&property,0,nil,&size,&uid)==noErr,
              let s=uid?.takeRetainedValue(), (s as String)=="local.sonata.714.v1" else {return 0}
        return d
    }
    private func read() -> Level? {
        var n=UInt32(4), m=UInt32(0), v=Float32(0)
        guard device != 0, output()==device,
              AudioObjectGetPropertyData(device,&volume,0,nil,&n,&v)==noErr,
              v.isFinite, v>=0, v<=1,
              AudioObjectGetPropertyData(device,&mute,0,nil,&n,&m)==noErr else{return nil}
        return Level(percent:Int((v*100).rounded()),muted:m != 0)
    }
    private func writable(_ property:AudioObjectPropertyAddress)->Bool {
        var p=property, can:DarwinBoolean=false
        return AudioObjectIsPropertySettable(device,&p,&can)==noErr && can.boolValue
    }
    private func set(_ state: Level) -> Bool {
        guard let old=read() else{return false}
        var scalar=Float32(state.percent)/100, bit=UInt32(state.muted ? 1:0)
        if state.percent != old.percent {
            guard device==output(),AudioObjectSetPropertyData(device,&volume,0,nil,4,&scalar)==noErr else{return false}
        }
        if old.muted != state.muted || read()?.muted != state.muted {
            guard device==output(),AudioObjectSetPropertyData(device,&mute,0,nil,4,&bit)==noErr else{return false}
        }
        return true
    }
    func stop() {
        flush?.cancel(); flush=nil
        if let l=listener,device != 0 {
            AudioObjectRemovePropertyListenerBlock(device,&volume,.main,l)
            AudioObjectRemovePropertyListenerBlock(device,&mute,.main,l)
        }
        device=0;session=0;listener=nil;observed=nil;target=nil
        stagedVolume=nil;stagedMute=nil;revision=0;waitingUntil=0
    }
    func routeChanged() {
        if device != 0 && device != output() { stop() }
    }
    private func listen() {
        let l:AudioObjectPropertyListenerBlock={ [weak self] _,_ in self?.changed() }
        listener=l
        AudioObjectAddPropertyListenerBlock(device,&volume,.main,l)
        AudioObjectAddPropertyListenerBlock(device,&mute,.main,l)
    }
    private func changed() {
        guard let old=observed, let level=read(), old != level else{return}
        observed=level
        if old.percent != level.percent { stagedVolume=level.percent }
        if old.muted != level.muted { stagedMute=level.muted }
        schedule()
    }
    private func schedule(){
        guard flush==nil else{return}
        let work=DispatchWorkItem{[weak self] in self?.commit()}
        flush=work
        DispatchQueue.main.asyncAfter(deadline:.now()+0.045,execute:work)
    }
    private func commit() {
        flush=nil
        guard device != 0, device==output(), session>0 else{stop();return}
        guard stagedVolume != nil || stagedMute != nil else{return}
        revision += 1
        var event:Packet=["op":"levels","revision":revision,"session":session]
        if let n=stagedVolume {event["volume"]=n}
        if let m=stagedMute {event["muted"]=m}
        stagedVolume=nil;stagedMute=nil
        waitingUntil=now+4
        send(event)
    }
    func menuVolume(_ value:Int) {
        guard let old=observed, (0...100).contains(value) else{return}
        let next=Level(percent:value,muted:value>0 ? false:old.muted)
        if set(next) {changed()}
    }
    func menuMute() {
        guard var next=observed else{return}
        next.muted.toggle()
        if set(next) {changed()}
    }

    @discardableResult func synchronize(_ p:Packet)->Bool {
        guard (p["phase"] as? String)=="live",let id=p["session"] as? Int,id>0,
              let v=p["roomVolume"] as? Int,(0...100).contains(v),let m=p["roomMuted"] as? Bool else{
            stop();return false
        }
        let d=output()
        guard d != 0 else{stop();return false}
        let room=Level(percent:v,muted:m)
        if d != device || session != id {
            stop()
            device=d;session=id
            volume.mSelector=kAudioDevicePropertyVolumeScalar
            if !writable(volume) {volume.mSelector=kAudioHardwareServiceDeviceProperty_VirtualMainVolume}
            guard writable(volume),writable(mute),set(room) else{stop();return false}
            // Ignore the previous driver default and our initial notifications.
            target=room
            if read()==room {observed=room;listen()}
            return observed != nil
        }
        if observed==nil {
            guard set(room),read()==room else{return false}
            target=room;observed=room;listen()
            return true
        }
        // Poll as a fallback for coalesced notifications, before applying new room data.
        changed()
        if flush != nil || ((p["levelAck"] as? Int ?? 0)<revision && now<waitingUntil){return true}
        if room != target || observed != room {
            // Older level notifications read back the current hardware state.
            observed=nil
            guard set(room), read()==room else{stop();return false}
            target=room;observed=room
        }
        return true
    }
}
