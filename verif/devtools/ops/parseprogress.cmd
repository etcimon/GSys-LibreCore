python3 - <<'PY'
from pathlib import Path
import re,collections
for tag in ['hyp8-witness-zicclsmfix','hyp8-witness-zicclsm-all3','hyp8-witness-zicclsm-all4']:
 p=Path('/opt/testharness/runs')/tag/'output/run-hyp8.log'
 print('\n===',tag)
 if not p.exists(): print('missing');continue
 print('size',p.stat().st_size)
 txt=p.read_text(errors='replace')
 rows=[]
 for ln in txt.splitlines():
  if '[cycprog]' not in ln: continue
  cyc=re.search(r'cyc=(\d+)',ln); core=re.search(r'gen_core\[(\d+)\]',ln); hart=re.search(r'hart=(\d+)',ln); ret=re.search(r'retired=(\d+)',ln); pc=re.search(r'last_pc=([0-9a-f]+)',ln)
  if cyc and core and hart and ret and pc:
   rows.append((int(cyc.group(1)),int(core.group(1)),int(hart.group(1)),int(ret.group(1)),pc.group(1)))
 print('rows',len(rows),'cycles',sorted(set(r[0] for r in rows))[-8:])
 latest=max((r[0] for r in rows),default=-1)
 for r in sorted([r for r in rows if r[0]==latest]): print('latest',r)
 # trajectory for core0 hart0 and core0 hart1 and max hart retired
 for ch in [(0,0),(0,1),(1,0),(3,1)]:
  rr=[r for r in rows if (r[1],r[2])==ch]
  print('traj',ch,[(r[0],r[3],r[4]) for r in rr[-10:]])
 # first repeated no-retire boundary per key: deltas consecutive million cycles
 for ch in sorted(set((r[1],r[2]) for r in rows)):
  rr=[r for r in rows if (r[1],r[2])==ch]
  z=[]
  for a,b in zip(rr,rr[1:]):
   if b[3]==a[3] and not z: z=(a,b)
  if z: print('first_flat',ch,(z[0][0],z[0][3],z[0][4]),'->',(z[1][0],z[1][3],z[1][4]))
PY
