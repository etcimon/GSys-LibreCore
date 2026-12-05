python3 - <<'PY'
from pathlib import Path
import re,json,os,subprocess,hashlib
R=Path('/opt/testharness/runs')
print('=== processes ===')
ps=subprocess.check_output(['ps','-eo','pid,etime,pcpu,args'],text=True)
for ln in ps.splitlines():
 if 'hyp8-witness-zicclsm' in ln and 'grep' not in ln: print(ln[:420])
print('\n=== t4 directed evidence ===')
for root in sorted(R.glob('hyp8-zicclsm-all-t4*')):
 print('root',root)
 for p in sorted(root.rglob('*')):
  if p.is_file() and p.name in ('results.json','result.json','witness.json','run-hyp8.log','build_driver.log'):
   print(' file',p.relative_to(root),p.stat().st_size)
 # scan logs/results compactly
 for p in sorted(root.rglob('*')):
  if not p.is_file() or p.stat().st_size>50_000_000: continue
  if p.suffix not in ('.log','.json','.txt') and p.name not in ('log','out'): continue
  try: txt=p.read_text(errors='replace')
  except: continue
  if 'mc_zicclsm_ooo_overlap' in txt or 'program exit code' in txt or 'tohost' in txt or 'PASS' in txt:
   print(' scan',p.relative_to(root))
   for ln in txt.splitlines():
    if any(k in ln for k in ['mc_zicclsm_ooo_overlap','program exit code','tohost','PASS','FAIL','wedged','verdict']): print('  ',ln[-260:])
print('\n=== witness logs ===')
for tag in ['hyp8-witness-zicclsmfix','hyp8-witness-zicclsm-all3','hyp8-witness-zicclsm-all4']:
 p=R/tag/'output/run-hyp8.log'
 print('\n--',tag,'exists',p.exists(),'size',p.stat().st_size if p.exists() else 0)
 if not p.exists(): continue
 txt=p.read_text(errors='replace')
 rows=[]
 for ln in txt.splitlines():
  if '[cycprog]' not in ln: continue
  cyc=re.search(r'cyc=(\d+)',ln); core=re.search(r'gen_core\[(\d+)\]',ln); hart=re.search(r'hart=(\d+)',ln); ret=re.search(r'retired=(\d+)',ln); pc=re.search(r'last_pc=([0-9a-f]+)',ln)
  if cyc and core and hart and ret and pc: rows.append((int(cyc.group(1)),int(core.group(1)),int(hart.group(1)),int(ret.group(1)),pc.group(1)))
 print(' cycprog rows',len(rows),'cycles',sorted(set(r[0] for r in rows))[-12:])
 latest=max((r[0] for r in rows),default=-1)
 print(' latest cycle',latest)
 for r in sorted([r for r in rows if r[0]==latest]): print('  latest',r)
 rr=[r for r in rows if (r[1],r[2])==(0,0)]
 print(' boot trajectory',[(r[0],r[3],r[4]) for r in rr[-16:]])
 print(' crossed_14.5M',any(r[0]>=14500000 for r in rr),'boot_retired_at_last',rr[-1][3] if rr else None)
 # any flat boot intervals after 5M
 flats=[]
 for a,b in zip(rr,rr[1:]):
  if b[3]==a[3]: flats.append((a,b))
 print(' boot flat intervals',[(a[0],a[3],a[4],b[0]) for a,b in flats[-5:]])
 lines=txt.splitlines()
 for key in ['[uart]','uart','printc','OpenSBI','Linux version','tohost','SUCCESS','mc_verdict','[hang]']:
  hits=[ln for ln in lines if key.lower() in ln.lower()]
  print(' ',key,'count',len(hits),'last',hits[-1][-300:] if hits else '')
print('\n=== witness json files ===')
for tag in ['hyp8-witness-zicclsmfix','hyp8-witness-zicclsm-all3','hyp8-witness-zicclsm-all4']:
 for p in sorted((R/tag).rglob('*.json')):
  try:
   print(tag,p.relative_to(R/tag),p.read_text(errors='replace')[:1000].replace('\n',' '))
  except: pass
PY
