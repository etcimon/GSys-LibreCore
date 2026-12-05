python3 - <<'PY'
from pathlib import Path
import re,json,os,subprocess
for tag in ['hyp8-witness-zicclsmfix','hyp8-witness-zicclsm-all3','hyp8-witness-zicclsm-all4']:
 p=Path('/opt/testharness/runs')/tag/'output/run-hyp8.log'
 print('===',tag,'exists',p.exists())
 if not p.exists(): continue
 data=p.read_bytes()[-1500000:].decode('utf-8','replace')
 lines=data.splitlines()
 cyc=[]
 for ln in lines:
  if 'cycprog' in ln: cyc.append(ln[-400:])
 print('cycprog_last',cyc[-1] if cyc else 'none')
 print('cycprog_count',len(cyc))
 for key in ['uart','[hang]','idle.halted','tohost','SUCCESS','printc']:
  hits=[ln[-300:] for ln in lines if key.lower() in ln.lower()]
  print(key,len(hits),hits[-2:] if hits else '')
# parse latest per-hart from last cycprog line with compact regex
for tag in ['hyp8-witness-zicclsmfix','hyp8-witness-zicclsm-all3','hyp8-witness-zicclsm-all4']:
 p=Path('/opt/testharness/runs')/tag/'output/run-hyp8.log'
 if not p.exists(): continue
 txt=p.read_bytes()[-300000:].decode('utf-8','replace')
 ln=''
 for x in reversed(txt.splitlines()):
  if 'cycprog' in x: ln=x;break
 cyc=re.search(r'cyc=(\d+)',ln)
 print('SUM',tag,'cyc',cyc.group(1) if cyc else '?','len',len(ln))
 print(ln[-1200:])
PY
