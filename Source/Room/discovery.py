"""Discover Sonos rooms without changing playback. Identity survives DHCP and renames."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import json,os,re,socket,subprocess,tempfile
import soco
from .room import _lan

ID=re.compile(r'RINCON_([0-9A-F]{12})[0-9A-F]{5}')
def resolve(uid):
    match=ID.fullmatch(uid)
    if not match:raise ValueError('Invalid speaker ID')
    return _lan(socket.gethostbyname('Sonos-'+match[1]+'.local'))

def browse(mode,kind):
    # Bonjour reports the Sonos player ID as the first part of the instance.
    p=subprocess.Popen(['/usr/bin/dns-sd',mode,kind,'local.'],
                       stdout=subprocess.PIPE,stderr=subprocess.DEVNULL)
    try:
        data=p.communicate(timeout=2.5)[0]
    except subprocess.TimeoutExpired:
        p.terminate()
        try:data=p.communicate(timeout=1)[0]
        except subprocess.TimeoutExpired:
            p.kill()
            data=p.communicate()[0]
    return data.decode('utf8','replace').splitlines()

def models():
    # Match the Sonos and AirPlay DNS-SD records by MAC. This works even
    # before local HTTP access, and is never used to authorize playback.
    found={}
    for line in browse('-Z','_airplay._tcp'):
        if ' TXT ' not in line:continue
        fields=dict(re.findall(r'"(manufacturer|model|deviceid)=([^"]+)"',line))
        if fields.get('manufacturer')!='Sonos' or fields.get('model')!='Era 300':continue
        mac=fields.get('deviceid','').replace(':','').upper()
        if not re.fullmatch('[0-9A-F]{12}',mac):continue
        label=line.split('._airplay._tcp')[0].strip()
        label=re.sub(r'\\([0-9]{3})',lambda m:chr(int(m[1])),label).replace(r'\ ',' ')
        found[mac]=' '.join(label.split())[:72] or 'Era 300'
    return found

def advertised():
    seen=set()
    for line in browse('-B','_sonos._tcp'):
        found=ID.search(line)
        if not found:continue
        if ' Add ' in line:seen.add(found[0])
        elif ' Rmv ' in line:seen.discard(found[0])
    return seen

def inspect(uid,ip):
    try:
        ip=_lan(ip) if ip else resolve(uid)
        dev=soco.SoCo(ip)
        info=dev.get_speaker_info(refresh=True,timeout=2) or {}
        actual=info.get('uid','')
        if not ID.fullmatch(actual) or (uid and actual!=uid):return
        if not re.search(r'\bera\s+300\b',info.get('model_name',''),re.I):return
        mac=re.sub('[^a-fA-F0-9]','',info.get('mac_address','')).upper()
        if mac and actual[7:19]!=mac:return
        name=' '.join((info.get('zone_name') or 'Era 300').split())[:72]
        return dict(uid=actual,name=name,ip=ip)
    except Exception:return

def discover():
    with ThreadPoolExecutor(max_workers=2) as pool:
        browseIDs=pool.submit(advertised)
        browseModels=pool.submit(models)
        try:ids=browseIDs.result()
        except OSError:ids=set()
        try:names=browseModels.result()
        except OSError:names={}
    def query(items):
        with ThreadPoolExecutor(max_workers=6) as pool:
            return [r for r in pool.map(lambda pair:inspect(*pair),items) if r]
    rooms=query([(uid,None) for uid in sorted(ids)[:48]])
    verified={r['uid'] for r in rooms}
    for uid in sorted(ids-verified):
        name=names.get(uid[7:19])
        if name:rooms.append(dict(uid=uid,name=name,ip=None))
    if not rooms:
        try:devices=soco.discover(timeout=2,allow_network_scan=False) or []
        except Exception:devices=[]
        rooms=query([(None,d.ip_address) for d in devices][:48])
    return {r['uid']:r for r in sorted(rooms,key=lambda r:(r['name'].casefold(),r['uid']))}

class Speakers:
    def __init__(self,path):
        self.path=Path(path)
        self.rooms={}
        self.choice=''
        self.saved=''
        try:
            value=json.loads(self.path.read_text())['uid']
            if ID.fullmatch(value):self.saved=value
        except (OSError,ValueError,KeyError,TypeError):pass

    def refresh(self):
        self.rooms=discover()
        self.choice=self.saved if self.saved in self.rooms else ''
        if not self.saved and len(self.rooms)==1:self.choice=next(iter(self.rooms))

    def choose(self,uid):
        if uid not in self.rooms:raise ValueError('Unavailable speaker')
        with tempfile.NamedTemporaryFile(mode='w',dir=self.path.parent,delete=False) as f:
            json.dump({'uid':uid},f)
        try:os.replace(f.name,self.path)
        finally:Path(f.name).unlink(missing_ok=True)
        self.saved=self.choice=uid

    def menu(self):
        return [dict(uid=r['uid'],name=r['name']+' · '+r['uid'][15:19]) for r in self.rooms.values()]
