"""Install or remove the matching Sonata Core Audio device. No ongoing privileged process."""
import shutil, hashlib, plistlib, os, sys, re, subprocess, tempfile, time
from pathlib import Path
ROOT=Path(__file__).resolve().parent
SRC=ROOT/'PCM'/'Sonata.driver' if ROOT.name=='Bridge' else ROOT.parent/'Sonata.app'/'Contents'/'Resources'/'Bridge'/'PCM'/'Sonata.driver'
V1=dict(info='4cb8121a841bcb7aef66929c9f870cd667ce43ab713e358f229e13d5063fad8d',
        sig='6686de10a28a2fe11b36cbb86dcbacc827cfc4ea116b4dabf1845e5aee629e9b',
        binary='ff1c7ce40ebe5c0ac5d415ff57815b098c64784dd3e266f626cabe36d1383fad')
V12=dict(info='f793d8d15e8789a4556cfab5dd1f158f4e7c0b095d598316e92629af3b18522c',
         sig='6686de10a28a2fe11b36cbb86dcbacc827cfc4ea116b4dabf1845e5aee629e9b',
         binary='cb09a5eacb7e8ae9e56faeb987a8c7e7e754ba264e7990b95a8cae1c03966c80')
V13=dict(info='b21d8221b8225b943496724485b00d5d26f3f74bf7d6f459aa81999f5fa56065',
         sig='6686de10a28a2fe11b36cbb86dcbacc827cfc4ea116b4dabf1845e5aee629e9b',
         binary='506d112621672f7fb589019f8d02fcb18e34fd02d2221801a8d661661fee45ea')
# This local build has a per-user pairing fingerprint. Only its exact
# signed driver may be replaced by a subsequent rebuild.
V14=dict(info='cd7c0b7af1633c6ef39f5b4460079c7c3d0415529068ac8c0648f4bb15155c19',
         sig='6686de10a28a2fe11b36cbb86dcbacc827cfc4ea116b4dabf1845e5aee629e9b',
         binary='4e1c00d343d247d5e12b6425bf14f859c0a7df7d1efe4efb6c59e3f26677ae55')
DEST=Path('/Library/Audio/Plug-Ins/HAL/Sonata.driver')
FILES={'info':'Info.plist','sig':'_CodeSignature/CodeResources','binary':'MacOS/Sonata'}
APPLESCRIPT="""on run argv
with timeout of 300 seconds
do shell script (item 1 of argv) with administrator privileges
end timeout
end run"""
HEAD=r"""
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
umask 022
base=/Library/Audio/Plug-Ins
dst="$base/HAL/Sonata.driver"
test ! -L "$dst" || exit 19
stage=$(/usr/bin/mktemp -d "$base/.sonata.XXXXXX")
rollback(){
    if [ -d "$stage/prior.driver" ] && [ ! -e "$dst" ]; then
        /bin/mv "$stage/prior.driver" "$dst" || return 1
    fi
    /bin/rm -rf "$stage"
}
trap rollback EXIT
verify(){
    [ "$(/usr/bin/shasum -a 256 "$1" | /usr/bin/cut -d ' ' -f 1)" = "$2" ] || exit 23
}
"""
INSTALL=r"""
src=@DIR@
b="$stage/Sonata.driver"
mkdir -p "$b/Contents/MacOS" "$b/Contents/_CodeSignature"
copy_one(){
    [ -f "$src/$1" ] && [ ! -L "$src/$1" ] || exit 22
    /usr/bin/install -o root -g wheel -m "$3" "$src/$1" "$b/Contents/$2"
    verify "$b/Contents/$2" "$4"
}
copy_one info Info.plist 644 @info@
copy_one sig _CodeSignature/CodeResources 644 @sig@
copy_one binary MacOS/Sonata 755 @binary@
/usr/bin/codesign --verify --deep --strict "$b"
@CHECK@
/bin/mv -n "$b" "$dst"
test ! -e "$b" || exit 24
"""
REMOVE=r"""
test -d "$dst" || exit 27
verify "$dst/Contents/Info.plist" @info@
verify "$dst/Contents/_CodeSignature/CodeResources" @sig@
verify "$dst/Contents/MacOS/Sonata" @binary@
/usr/bin/codesign --verify --deep --strict "$dst"
/bin/mv "$dst" "$stage/Sonata.driver"
"""
TAIL=r"""
/usr/bin/killall -TERM coreaudiod 2>/dev/null || true
"""
UPGRADE=r"""
test -d "$dst" || exit 21
verify "$dst/Contents/Info.plist" @old_info@
verify "$dst/Contents/_CodeSignature/CodeResources" @old_sig@
verify "$dst/Contents/MacOS/Sonata" @old_binary@
/usr/bin/codesign --verify --deep --strict "$dst"
/bin/mv "$dst" "$stage/prior.driver"
"""
def digests(path):
    return {k:hashlib.sha256((path/'Contents'/name).read_bytes()).hexdigest() for k,name in FILES.items()}

def operate(op,SRC=SRC):
    if op not in ('install','remove','check'):raise SystemExit('Use install, remove or check')
    def verify(d):
        subprocess.run(['/usr/bin/codesign','--verify','--strict','--deep',d],check=True)
        if d.is_symlink() or plistlib.loads((d/'Contents/Info.plist').read_bytes())['CFBundleIdentifier']!='local.sonata.driver':
            raise SystemExit('Unexpected bundle, leaving it untouched.')
    verify(SRC)
    hashes=digests(SRC)
    upgrade=False
    prior=V1
    if DEST.exists() or DEST.is_symlink():
        verify(DEST)
        old=digests(DEST)
        upgrade=op=='install' and old in (V1,V12,V13,V14) and old!=hashes
        if upgrade:prior=old
        if old!=hashes and not upgrade:raise SystemExit('Existing Sonata driver differs. Use its matching uninstaller.')
        if op!='remove' and not upgrade:print('Sonata driver installed and verified.');return
    elif op=='remove':print('No Sonata driver installed.');return
    elif op=='check':raise SystemExit('Driver not installed.')
    with tempfile.TemporaryDirectory(prefix='sonata-',dir='/private/tmp') as td:
        if not re.fullmatch(r'/private/tmp/sonata-[a-zA-Z0-9_]{6,32}',td):raise SystemExit('Unexpected staging directory.')
        cmd=(HEAD+(INSTALL if op=='install' else REMOVE)+TAIL).replace('@DIR@',td)
        cmd=cmd.replace('@CHECK@',UPGRADE if upgrade else 'test ! -e "$dst" || exit 20')
        for k,name in FILES.items():
            cmd=cmd.replace('@old_'+k+'@',prior[k])
            if op=='install':
                (Path(td)/k).write_bytes((SRC/'Contents'/name).read_bytes())
            cmd=cmd.replace('@'+k+'@',hashes[k])
        subprocess.run(['/bin/sh','-n'],input=cmd,text=True,check=True)
        print('Authorizing the Sonata virtual audio device. Mac audio may briefly restart.',flush=True)
        subprocess.run(['/usr/bin/osascript','-e',APPLESCRIPT,cmd],check=True)
    if op=='install':
        verify(DEST)
        if hashes!=digests(DEST):raise SystemExit('Installed device mismatch.')
    elif DEST.exists():raise SystemExit('Device still installed.')
    print('Sonata driver '+('installed.' if op=='install' else 'removed.'))

def setup(op):
    if op=='install':
        raise SystemExit('Open Sonata.app to install its paired audio driver.')
    if op not in ('setup','check','remove'):raise SystemExit('Use check or remove')
    if op=='setup':
        digest=sys.stdin.buffer.read(32)
    elif DEST.exists():
        digest=plistlib.loads((DEST/'Contents/Info.plist').read_bytes()).get('SonataOutputFingerprint')
        if digest is None:return operate(op)
    else:return operate(op)
    if not isinstance(digest,bytes) or len(digest)!=32:raise SystemExit('Invalid pairing.')
    subprocess.run(['/usr/bin/codesign','--verify','--strict','--deep',SRC],check=True)
    # Personalize an unprivileged temporary copy. Only the public digest
    # crosses this boundary. The sealed app itself remains portable.
    with tempfile.TemporaryDirectory(prefix='sonata-pair-') as tmp:
        staged=Path(tmp)/'Sonata.driver'
        shutil.copytree(SRC,staged)
        info=staged/'Contents/Info.plist'
        properties=plistlib.loads(info.read_bytes())
        properties['SonataOutputFingerprint']=digest
        info.write_bytes(plistlib.dumps(properties))
        subprocess.run(['/usr/bin/codesign','--force','--sign','-',staged],check=True)
        new=op=='setup' and (not DEST.exists() or digests(DEST)!=digests(staged))
        operate('install' if op=='setup' else op,staged)
        if new:sys.exit(10)

if __name__=='__main__':
    try:setup(sys.argv[1])
    except subprocess.CalledProcessError:sys.exit(1)
