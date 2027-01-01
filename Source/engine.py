"""Sonata's nonprivileged local music bridge. Commands and UI state travel over pipes."""
from __future__ import annotations
import contextlib, fcntl, json, os, queue, signal, socket, subprocess, sys, threading, time
from pathlib import Path
ROOT=Path(__file__).resolve().parent
if __name__=='__main__':
    sys.path[:0]=[str(ROOT),str(ROOT/'Libraries')]
from Room.room import Room, RoomError, RoomUnavailable
from Stream.streaming import LiveServer, MAX_SECONDS

# A shared app can run from a read-only location.
DATA=Path.home()/'Library/Application Support/Sonata/.session'
DATA.parent.mkdir(parents=True,exist_ok=True,mode=0o700)
from Room.discovery import Speakers,resolve
DEVICE='local.sonata.714.v1'
clock=time.monotonic

class Problem(Exception): pass

def put(name,value):
    path=DATA/name
    staging=path.with_suffix('.'+str(os.getpid())+'.new')
    DATA.mkdir(mode=0o700,exist_ok=True)
    with staging.open('x') as f:json.dump(value,f,ensure_ascii=False)
    staging.replace(path)

def get(name):
    try:return json.loads((DATA/name).read_text())
    except (OSError,ValueError):return {}

def clear(name):
    (DATA/name).unlink(missing_ok=True)

def route(op='inspect',*args):
    try:
        proc=subprocess.run([ROOT/'PCM'/'route',op,*args],capture_output=True,timeout=8)
        obj=json.loads(proc.stdout)
    except (OSError,ValueError,subprocess.TimeoutExpired):
        raise Problem('Core Audio is unavailable. Check Sound settings.')
    if not obj['ok']:raise Problem(obj.get('error') or 'The Mac output changed.')
    return obj

def address(uid,known=None):
    try:
        ip=known or resolve(uid)
        with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as sock:
            sock.connect((ip,1400))
            return sock.getsockname()[0],ip
    except OSError:raise Problem('Cannot find Sonos. Check Wi-Fi and Local Network access.')

def note(exc):
    return str(exc) if isinstance(exc,(RoomError,Problem)) else 'Could not start local playback ('+type(exc).__name__+').'

class Deselected(Exception):
    """The user changed outputs while connecting."""

def metrics(stats):
    return {key:stats.get(key) for key in (
        'pcm_health','max_encoder_gap_ms','max_send_gap_ms','overruns','reconnects',
        'active_channels','height_channels','cache_bytes','bytes_sent','peak')}

# Save a manual override beside the app. The default requires no preference file.
SYNC_FILE=DATA.parent/'.video-sync'
DEFAULT_MS=1150
def valid_delay(value):
    return type(value) is int and 0<=value<=3000

def save_sync(value):
    if value==DEFAULT_MS:
        SYNC_FILE.unlink(missing_ok=True)
        return
    temp=SYNC_FILE.with_name('.video-sync-'+str(os.getpid()))
    try:
        with temp.open('x') as f:f.write(str(value))
        temp.replace(SYNC_FILE)
    finally:
        temp.unlink(missing_ok=True)

def saved_sync():
    try:
        value=int(SYNC_FILE.read_text())
        return value if valid_delay(value) else None
    except (OSError,ValueError):return None

class Engine:
    def __init__(self, *, output_key):
        self._output_key=output_key
        self.speakers=Speakers(DATA.parent/'speaker.json')
        self.scanned=0
        self.next_scan=0
        self.room=self.server=None
        self.previous=''
        self.before=None
        self.work=queue.Queue()
        self.ending=threading.Event()
        self.status={}
        self.last={}
        self.warning=''
        self.last_quality={}
        self.last_check=self.last_poll=self.last_route=0
        self.active=False
        self.trigger=''
        self.failures=0
        self.retries=0
        self.session=0
        self.levelAck=0
        self.sync_supported=False
        self.sync_applied=None
        self.sync_estimate=None
        self.sync_error=''
        self.startup_sync=True
        self.sample_at=0
        self.levelLock=threading.Lock()
        self.pending=None

    def update_sync(self,device):
        self.sync_supported=bool(device.get("adjustable"))
        delay=device.get("delayMs")
        self.sync_applied=delay if valid_delay(delay) else None
        if self.startup_sync and self.sync_supported:
            self.startup_sync=False
            value=saved_sync()
            if value is not None and value!=delay:self.set_sync(value,False)

    def set_sync(self,value,persist=True):
        if not valid_delay(value) or not self.sync_supported:return
        self.sync_error=''
        try:
            result=route("sync",str(value))
            if result.get("delayMs")!=value:raise Problem("Core Audio did not confirm the new setting.")
            self.sync_applied=value
            if persist:save_sync(value)
        except Problem as exc:
            self.sync_error=str(exc)
        except OSError:
            self.sync_error="Applied for now. Could not save the setting."

    def emit(self,phase,title,detail='',**fields):
        obj=dict(speakers=self.speakers.menu(),speaker=self.speakers.choice,
                 savedMissing=bool(self.speakers.saved and not self.speakers.choice),
                 phase=phase,title=title,detail=detail,videoDelay=self.sync_applied,
                 syncSupported=self.sync_supported,syncError=self.sync_error,
                 estimateMs=self.sync_estimate if phase=='live' else None,**fields)
        if self.last==obj:return
        self.last=obj
        try:print(json.dumps(obj,ensure_ascii=False),flush=True)
        except OSError:self.ending.set()


    def recover_room(self):
        record=get('room.json')
        if record.get('url'):
            uid=record.get('uid','')
            _,ip=address(uid,self.speakers.rooms.get(uid,{}).get('ip'))
            Room(ip,uid).recover(record['url'],record)
            clear('room.json')

    def recover(self):
        state=get('route.json')
        if state.get('previous') is not None:
            route('restore',state['previous'])
            clear('route.json')
        self.recover_room()

    def listen(self):
        try:
            for line in sys.stdin.buffer:
                try:cmd=json.loads(line)
                except ValueError:continue
                if not isinstance(cmd,dict):continue
                if cmd.get('op')=='quit':break
                if cmd.get('op')=='levels':
                    self.queue_levels(cmd)
                else:self.work.put(cmd)
        finally:
            self.ending.set()
            self.work.put({'op':'quit'})

    def queue_levels(self,cmd):
        # Merge rapid keyboard repeats and slider drags while one LAN update is pending.
        if type(cmd.get('revision')) is not int or type(cmd.get('session')) is not int:return
        with self.levelLock:
            if self.pending is None:
                self.pending=dict(cmd)
                self.work.put({'op':'flush'})
            elif self.pending['session']!=cmd['session']:self.pending=dict(cmd)
            elif self.pending['revision']<cmd['revision']:self.pending.update(cmd)

    def apply_levels(self):
        with self.levelLock:
            command,self.pending=self.pending,None
        if (not self.active or not command or command['session']!=self.session
                or command['revision']<=self.levelAck):return
        def selected():
            return not self.ending.is_set() and bool(route()['selected'])
        volume=command.get('volume')
        muted=command.get('muted')
        if volume is not None and (type(volume) is not int or not 0<=volume<=100):return
        if muted is not None and type(muted) is not bool:return
        if volume is None and muted is None:return
        if not selected():raise Deselected()
        try:
            v,m=self.room.set_levels(volume,muted,selected)
            self.status.update(volume=v,muted=m)
        finally:
            self.levelAck=command['revision']

    def ensure_selected(self):
        if self.ending.is_set() or not route()['selected']:raise Deselected()

    def stop_stream(self):
        # The native helper also stops forwarding audio on an output change.
        if self.server:
            self.server.close()
            self.server=None
        if self.room:
            room,self.room=self.room,None
            room.stop()
            clear('room.json')

    def disconnect(self,restore=True):
        self.active=False
        problems=[]
        if self.room or self.before is not None:
            self.emit('busy','Disconnecting','Closing the local stream.')
        if self.before is not None:
            try:
                if restore:route('restore',self.before)
                clear('route.json')
                self.before=None
            except Exception as exc:problems.append(note(exc))
        try:self.stop_stream()
        except Exception as exc:problems.append(note(exc))
        self.status={}
        self.last_quality={}
        self.trigger=''
        with contextlib.suppress(OSError):DATA.rmdir()
        if problems:raise Problem(' '.join(problems))

    def connect(self,device,manual=False):
        self.warning=''
        self.trigger='menu' if manual else 'sound'
        self.retries=0
        self.emit('busy','Connecting to Sonos','All apps using Sonos · 7.1.4 will play on the Era 300.')
        if not device['present']:raise Problem('Run the Sonata driver installer first.')
        if device['selected']:
            self.before=self.previous if self.previous!=DEVICE else ''
        elif manual and device['output']:
            self.before=device['output']
        else:raise Deselected()
        put('route.json',{'previous':self.before})
        current=route('prepare' if device['selected'] else 'select',*(() if device['selected'] else (self.before,)))
        if not current['selected']:raise Deselected()
        if not current['ready']:raise Problem('The 7.1.4 device is unavailable. Check Sound settings.')
        self.recover_room()
        uid=self.speakers.choice
        host,ip=address(uid,self.speakers.rooms[uid]['ip'])
        self.room=Room(ip,self.speakers.choice)
        limit=clock()+14
        while True:
            try:self.room.volume();break
            except RoomUnavailable:
                if clock()>=limit:raise
                self.emit('busy','Looking for Sonos','Allow Local Network access for Sonata if asked.')
                self.ending.wait(.8)
                self.ensure_selected()
        self.open_stream(host,ip)
    def renew(self):
        self.emit('busy','Renewing the stream','Keeping the selected Sound output.')
        self.stop_stream()
        self.ensure_selected()
        uid=self.speakers.choice
        host,ip=address(uid,self.speakers.rooms[uid]['ip'])
        self.room=Room(ip,self.speakers.choice)
        self.open_stream(host,ip)

    def open_stream(self,host,ip):
        self.emit('busy','Starting local audio','Connecting the Sonos · 7.1.4 output to the Era 300.')
        for attempt in range(2):
            self.ensure_selected()
            self.server=LiveServer(host,ip,output_key=self._output_key)
            self.server.start()
            try:
                self.room.start(self.server.url,allow_airplay=False,save=lambda x:put('room.json',x))
                break
            except RoomError as exc:
                # A rejected pairing can also make the speaker reject playback.
                stats=self.server.stats()
                if stats.get('error')=='output_pairing_failed':self.check_feed(stats)
                if attempt or not isinstance(exc,RoomUnavailable):raise
                self.retries+=1
                self.emit('busy','Retrying the connection','Checking the previous stream before trying again.')
                self.server.close()
                record=get('room.json')
                if record.get('url')==self.server.url:
                    self.room.recover(self.server.url,record)
                    clear('room.json')
                else:self.room.stop()
                self.ending.wait(.8)
                self.ensure_selected()
                self.room=Room(ip,self.speakers.choice)
        deadline=clock()+25
        while clock()<deadline:
            self.ensure_selected()
            stats=self.server.stats()
            self.check_feed(stats)
            try:status=self.room.status()
            except RoomUnavailable:
                self.ending.wait(.4)
                continue
            if not status.get('valid'):
                self.check_feed(self.server.stats())
                raise Problem('Sonos did not accept the stream.')
            if stats['ready'] and stats['connected'] and status['owned'] and status['state']=='PLAYING':
                self.status=status
                break
            self.ending.wait(.22)
        else:raise Problem('No audio reached Sonos. Check Wi-Fi and Local Network access for Sonata.')
        self.ensure_selected()
        self.session+=1
        self.levelAck=0
        self.active=True
        self.sync_estimate=None
        self.sample_at=0
        self.last_quality={}
        self.last_check=0
        self.last_poll=clock()
        self.failures=0

    def check_feed(self,stats):
        if stats.get('error') or stats.get('producer_end') is not None:
            self.ensure_selected()
            if stats.get('error')=='speaker_disconnected':raise Problem('The speaker disconnected. Check Wi-Fi.')
            if stats.get('error')=='output_pairing_failed':
                raise Problem('Sonata could not pair with its 7.1.4 output. Reopen Sonata and check that the matching driver is installed.')
            raise Problem('The stream stopped. Reconnect the Sonos · 7.1.4 output.')

    def monitor(self):
        stats=self.server.stats()
        self.check_feed(stats)
        if clock()-self.last_poll>1.15:
            self.status=self.room.status()
            if not self.status['valid']:raise Problem('Sonos changed sources. Select Sonos · 7.1.4 to reconnect.')
            self.last_poll=clock()
        if clock()>=self.sample_at:
            quality=self.room.quality()
            measured=self.server.estimate_latency(quality)
            quality.pop('clock',None)
            self.last_quality=quality
            if valid_delay(measured):self.sync_estimate=measured
            if stats.get('reconnects'):self.sync_estimate=None
            self.sample_at=clock()+(35 if self.sync_estimate is not None or stats['seconds']>30 else 7)
        if stats['seconds']>MAX_SECONDS-20:
            self.renew()
            return
        title='Streaming Mac audio'
        detail='Mac volume keys and Sound control the Era 300. All apps using this output share the speaker.'
        if self.status['muted'] or self.status['volume']==0:title='Sonos is muted'
        elif not stats['active_channels'] and stats.get('level_time'):
            title='Connected · Waiting for audio'
            detail='Play audio in any app using the Sonos · 7.1.4 output.'
        elif stats['active_channels']==2 and stats.get('level_time'):
            detail='Two channels active in the last two seconds. Stereo content stays stereo.'
        self.emit('live',title,detail,session=self.session,levelAck=self.levelAck,via=self.trigger,roomVolume=self.status['volume'],roomMuted=self.status['muted'],
                  channels=stats['active_channels'],heights=stats['height_channels'],
                  position=self.status['position'],elapsed=int(stats['seconds']),retries=self.retries,
                  **metrics(stats),**self.last_quality)

    def scan(self):
        self.emit('busy','Finding Era 300 speakers','Allow Local Network access if prompted.')
        self.speakers.refresh()
        self.scanned=clock()
        self.next_scan=self.scanned+20

    def step(self,cmd=None):
        op=(cmd or {}).get('op')
        if op in ('scan','speaker') and self.active:return
        if op=='speaker':
            try:self.speakers.choose(cmd.get('uid'))
            except (ValueError,OSError):raise Problem('Cannot save that speaker. Refresh speakers and try again.')
            self.warning=''
            op='route'
        if not self.active and (op=='scan' or (not self.speakers.choice and clock()>=self.next_scan)):
            self.scan()
            self.warning=''
            if op=='scan':op='route'
        if op=='sync':
            self.set_sync(cmd.get('value'))
        if op=='disconnect':
            self.warning=''
            self.disconnect()
        manual=op in ('connect','retry')
        if manual:self.warning=''
        # The native default-output notification is the normal trigger.
        # The slower check covers a lost change event around system sleep.
        if op in ('route','disconnect') or manual or clock()-self.last_route>8:
            device=route()
            self.last_route=clock()
            self.update_sync(device)
            if not device['selected'] and device['output']:
                self.previous=device['output']
                if self.active:self.disconnect(restore=False)
            if not self.active and (manual or device['selected']):
                if clock()-self.scanned>12 or (manual and not self.speakers.choice):self.scan()
                if self.speakers.choice:
                    self.connect(device,manual)
                elif device['selected']:
                    route('restore',self.previous if self.previous!=DEVICE else '')
            elif not device['present']:self.warning='Install the Sonata 7.1.4 device, then retry.'
        if self.active:
            if op=='flush':self.apply_levels()
            self.monitor()
        elif self.warning:self.emit('error','Check connection',self.warning)
        elif not self.speakers.rooms:
            self.emit('idle','No Era 300 found','Check Wi-Fi and Local Network access. Use Speaker → Refresh Speakers to try again.')
        elif not self.speakers.choice:
            self.emit('idle','Choose an Era 300','Your saved speaker is offline. Choose another in Speaker.' if self.speakers.saved else 'Choose a room from the Speaker menu. Sonata will remember it.')
        else:
            name=self.speakers.rooms[self.speakers.choice]['name']
            self.emit('idle','Ready for Mac audio',f'Choose Sonos · 7.1.4 in Sound to play on {name}.')

    def main(self):
        threading.Thread(target=self.listen,daemon=True).start()
        try:
            self.emit('busy','Starting Sonata','Checking the default sound output.')
            try:self.recover()
            except Exception as exc:self.warning=note(exc)
            cmd={'op':'route'}
            while not self.ending.is_set():
                try:
                    self.step(cmd)
                    self.failures=0
                except Deselected:
                    try:self.disconnect(restore=self.ending.is_set())
                    except Exception as exc:self.warning=note(exc)
                    self.last_route=0
                except Exception as err:
                    self.failures+=1
                    if not (self.active and self.failures<3 and isinstance(err,RoomUnavailable) and self.server and self.server.stats()['ready']):
                        self.warning=note(err)
                        if self.room or self.server or self.before is not None:
                            try:self.disconnect()
                            except Exception as exc:self.warning+=' '+note(exc)
                        self.emit('error','Check connection',self.warning)
                cmd=None
                try:cmd=self.work.get(timeout=.75 if self.active else 3)
                except queue.Empty:pass
        finally:
            try:self.disconnect()
            finally:
                with contextlib.suppress(OSError):DATA.rmdir()
                self.emit('idle','Sonata closed')

if __name__=='__main__':
    os.umask(0o077)
    lock=Path(__file__).open('rb')
    try:fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
    except BlockingIOError:sys.exit(3)
    # The first 32 bytes are binary. Remaining messages are newline-delimited JSON.
    output_key=sys.stdin.buffer.read(32)
    if len(output_key)!=32:
        print(json.dumps(dict(phase='error',title='Output pairing failed',detail='Quit and reopen Sonata.')),flush=True)
        sys.exit(2)
    bridge=Engine(output_key=output_key)
    del output_key
    for sig in (signal.SIGTERM,signal.SIGINT,signal.SIGHUP):
        signal.signal(sig,lambda *_:bridge.ending.set())
    bridge.main()
