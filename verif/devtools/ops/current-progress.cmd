python3 - <<'PY'
from pathlib import Path
import re,os,time
for tag in ['hyp8-witness-zicclsmfix','hyp8-witness-zicclsm-all3','hyp8-witness-zicclsm-all4']:
 p=Path('/opt/testharness/runs')/tag/'output/run-hyp8.log'
 print('===',tag,'mtime',time.strftime('%Y-%m-%d %H:%M:%S',time.gmtime(p.stat().st_mtime)),'bytes',p.stat().st_size)
 lines=p.read_bytes().decode('utf-8','replace').splitlines()
 cyc=[]
 for l in lines:
  if l.startswith('[cycprog]'):
   m=re.search(r'gen_core\[(\d+)\].*cyc=(\d+) hart=(\d+) retired=(\d+) last_pc=([0-9a-f]+)',l)
   if m: cyc.append((int(m.group(2)),int(m.group(1)),int(m.group(3)),int(m.group(4)),m.group(5)))
 maxcyc=max([x[0] for x in cyc],default=0)
 print('maxcyc',maxcyc)
 for row in cyc:
  if row[0]==maxcyc: print(' latest core%d hart%d retired=%d pc=%s'% (row[1],row[2],row[3],row[4]))
 # most recent non-cyc progress events and errors
 for pref in ['[hang]','[stall-census]','[smt-drain]']:
  xs=[l for l in lines if l.startswith(pref)]
  print(pref,'count',len(xs),'last',xs[-1][:260] if xs else '')
 print('last5')
 for l in lines[-5:]: print(l[:400])
print('===procs')
os.system("ps -eo pid,etime,pcpu,args | grep Variane_testharness | grep -v grep || true")
PY
