python3 - <<'PY'
from pathlib import Path
import re
R=Path('/opt/testharness/runs')
for tag in ['hyp8-witness-zicclsmfix','hyp8-witness-zicclsm-all3','hyp8-witness-zicclsm-all4']:
 p=R/tag/'output/run-hyp8.log'
 print('\n===',tag,'===')
 txt=p.read_text(errors='replace') if p.exists() else ''
 print('size',p.stat().st_size if p.exists() else 0)
 rows=[]
 for ln in txt.splitlines():
  if '[stall-census] periodic' not in ln: continue
  cyc=re.search(r'cyc=(\d+)',ln); core=re.search(r'gen_core\[(\d+)\]',ln); hart=re.search(r'hart=(\d+)',ln); ret=re.search(r'\bret=(\d+)',ln); ipc=re.search(r'ipc=([0-9.]+)',ln)
  if cyc and core and hart and ret:
   rows.append((int(cyc.group(1)),int(core.group(1)),int(hart.group(1)),int(ret.group(1)),float(ipc.group(1)) if ipc else None))
 print('stall rows',len(rows),'cycles',sorted(set(r[0] for r in rows))[-15:])
 latest=max((r[0] for r in rows),default=-1)
 print('latest stall cycle',latest)
 for r in sorted([r for r in rows if r[0]==latest])[:20]: print(' latest',r)
 boot=[r for r in rows if (r[1],r[2])==(0,0)]
 print('boot stall trajectory',boot[-20:])
 if len(boot)>1:
  print('boot ret delta last interval',boot[-1][3]-boot[-2][3] if boot[-1][0]!=boot[-2][0] else 'dupcycle')
 # cycprog rows when available
 cp=[]
 for ln in txt.splitlines():
  if '[cycprog]' not in ln: continue
  cyc=re.search(r'cyc=(\d+)',ln); core=re.search(r'gen_core\[(\d+)\]',ln); hart=re.search(r'hart=(\d+)',ln); ret=re.search(r'retired=(\d+)',ln); pc=re.search(r'last_pc=([0-9a-f]+)',ln)
  if cyc and core and hart and ret and pc: cp.append((int(cyc.group(1)),int(core.group(1)),int(hart.group(1)),int(ret.group(1)),pc.group(1)))
 print('cycprog cycles',sorted(set(r[0] for r in cp))[-10:])
 bc=[r for r in cp if (r[1],r[2])==(0,0)]
 print('boot cycprog trajectory',bc[-15:])
 # Decode last boot-hart PC if present
 if bc: print('last boot pc',hex(int(bc[-1][4],16)))
 # milestone scan
 lines=txt.splitlines()
 for key in ['[uart]','uart','OpenSBI','Linux version','random: crng','tohost','SUCCESS','mc_verdict','printc']:
  hits=[ln for ln in lines if key.lower() in ln.lower()]
  print(key,'count',len(hits),'last',hits[-1][-220:] if hits else '')
PY
