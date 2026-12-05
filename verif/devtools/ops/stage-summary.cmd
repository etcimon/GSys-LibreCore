python3 - <<'PY'
from pathlib import Path
import shutil, time
base=Path('/opt/testharness/runs/hyp8-summary-20261125-a/output')
base.mkdir(parents=True, exist_ok=True)
root=Path('/opt/testharness/runs')
files=[]
for tag,names in {
 'hyp8-zicclsm-all-t4':['results.json','hyp8_zicclsm.log','mc_store_load_new_line.log','mc_zicclsm_ooo_overlap.log','build_driver.log'],
 'hyp8-witness-zicclsmfix':['witness.json','run-hyp8.log','uart.txt'],
 'hyp8-witness-zicclsm-all3':['witness.json','run-hyp8.log','uart.txt'],
 'hyp8-witness-zicclsm-all4':['witness.json','run-hyp8.log','uart.txt'],
}.items():
    for name in names:
        src=root/tag/'output'/name
        if src.exists() and src.is_file():
            dst=base/f'{tag}--{name}'
            shutil.copyfile(src,dst)
            files.append((dst.name,dst.stat().st_size))
shutil.copyfile('/tmp/hyp8-summary.txt',base/'hyp8-summary.txt')
print('staged',len(files)+1,'files',sum(sz for _,sz in files),'bytes')
for n,sz in files: print(n,sz)
PY
