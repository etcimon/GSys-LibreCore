from pathlib import Path
import shutil,json,hashlib,subprocess
src=Path('.devin-tmp/hyp8-net-closure-netboot23-native')
dst=Path('.devin-tmp/hyp8-net-closure-netboot24-featfix')
if dst.exists(): shutil.rmtree(dst)
shutil.copytree(src,dst)
files=subprocess.check_output(['git','diff','--name-only','64ca602eb..HEAD'],text=True).splitlines()
copied=[]
for rel in files:
    if rel.startswith('.devin-tmp/') or not Path(rel).is_file(): continue
    out=dst/rel; out.parent.mkdir(parents=True,exist_ok=True); shutil.copy2(rel,out); copied.append(rel)
entries={}
for f in sorted(x for x in dst.rglob('*') if x.is_file() and x.name!='manifest.json'):
    entries[f.relative_to(dst).as_posix()]=hashlib.sha256(f.read_bytes()).hexdigest()
man={'files':entries,'flists':['verif/regress/remote/hyp8/Flist.hyp8_sim','build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/Flist.g6lc_hyp8'],'root':'/mnt/e/cva6'}
(dst/'manifest.json').write_text(json.dumps(man),encoding='utf-8')
print('closure files',len(entries),'overlay',len(copied))
