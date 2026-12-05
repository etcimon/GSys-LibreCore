import sys,time
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
LOG='/opt/testharness/runs/hyp8-bootwitness-lbypkill-1cpu/output/run-hyp8.log'
OUT='.devin-tmp/watch_lbypkill_boot.out'
seen=set()
with open(OUT,'w') as out:
 out.write('WATCH_START\n'); out.flush()
 while True:
  try:
   r=th.Remote(th.HOST); r.start_master()
   try:
    p=r.run(f"tail -100000 {LOG} 2>/dev/null | tr '\r' '\n' | grep -E '\[cycprog\]|Linux version|Memory:|Oops|Kernel panic|FAILED|%Error|SUCCESS' | tail -80",check=False,capture=True,timeout=25)
    txt=p.stdout or ''
   finally:r.close()
   lines=[x for x in txt.splitlines() if '[cycprog]' in x or 'Oops' in x or 'Kernel panic' in x or 'Linux version' in x or 'Memory:' in x or '%Error' in x or 'FAILED' in x]
   cyc=0; ret=0
   import re
   for x in lines:
    m=re.search(r'cyc=(\d+).*retired=(\d+)',x)
    if m: cyc=max(cyc,int(m.group(1))); ret=max(ret,int(m.group(2)))
   for milestone in (10000000,25000000,50000000,55850000,56000000,60000000,70000000,80000000):
    if cyc>=milestone and milestone not in seen:
     seen.add(milestone); out.write(f'MILESTONE cyc={cyc} retired={ret} mark={milestone}\n'); out.flush()
   interesting=[x for x in lines if '[cycprog]' not in x]
   if interesting:
    key='\n'.join(interesting[-8:])
    if key not in seen:
     seen.add(key); out.write('INTERESTING\n'+key+'\n'); out.flush()
   if cyc>=80000000:
    out.write(f'WATCH_DONE cyc={cyc} retired={ret}\n'); out.flush(); break
  except Exception as e:
   out.write('WATCH_ERR '+repr(e)+'\n'); out.flush()
  time.sleep(120)
