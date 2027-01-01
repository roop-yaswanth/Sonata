"""Build an isolated arm64 runtime and compile the bridge to bytecode."""
import compileall,os,shutil,subprocess,sys
from pathlib import Path
bridge=Path(sys.argv[1])
home=Path(sys.base_prefix)
rt=bridge/'Runtime'
lib=rt/'lib/python3.13'
run=subprocess.check_output
def binary(src,dest):
    if dest.exists():return
    dest.parent.mkdir(exist_ok=True,parents=True)
    run(['lipo',src,'-thin','arm64','-output',dest])
    dest.chmod(0o755)
    args=[]
    if dest.suffix=='.dylib' or dest.name=='Python':
        args+=['-id','@loader_path/'+dest.name]
    for line in run(['otool','-L',dest],text=True).splitlines()[1:]:
        path=Path(line.strip().split(' (')[0])
        if path==src or str(path).startswith(('/usr/lib/','/System/','@')):continue
        if not path.is_relative_to(home):raise ValueError(path)
        target=rt/path.relative_to(home)
        binary(path,target)
        args+=['-change',path,'@loader_path/'+os.path.relpath(target,dest.parent)]
    if args:run(['install_name_tool',*args,dest],stderr=subprocess.PIPE)
    run(['codesign','--force','--sign','-',dest],stderr=subprocess.PIPE)
binary(home/'Resources/Python.app/Contents/MacOS/Python',rt/'bin/python3.13')
stdlib=home/'lib/python3.13'
for obj in (stdlib/'lib-dynload').glob('*.so'):
    if obj.name.startswith(('_tkinter','_test','_ctypes_test','_curses','_xx','readline','_dbm')):continue
    binary(obj,lib/'lib-dynload'/obj.name)
for f in stdlib.rglob('*.py'):
    rel=f.relative_to(stdlib)
    if set(rel.parts)&{'site-packages','test','tests','idlelib','tkinter','ensurepip','turtledemo','venv','__pycache__'}:continue
    (lib/rel).parent.mkdir(exist_ok=True,parents=True)
    shutil.copyfile(f,lib/rel)
shutil.copyfile(stdlib/'LICENSE.txt',rt/'LICENSE.txt')
if not compileall.compile_dir(bridge,legacy=True,quiet=1,stripdir=str(bridge),force=True):raise SystemExit(1)
for file in bridge.rglob('*.py'):file.unlink()
run([rt/'bin/python3.13','-ISB','-c','import sys,ssl,sqlite3; assert sys.prefix==sys.argv[1],sys.prefix',rt])
