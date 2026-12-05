import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
import os
from pathlib import Path
p=Path('/opt/testharness/runs/watch_openwrt7.py')
p.write_text(r"""
import time,re,os
Ds=['hyp8-bootwitness-iqkill-canonical400','hyp8-bootwitness-iqkill-openwrt-norand','hyp8-bootwitness-iqkill-openwrt-norand64','hyp8-bootwitness-iqkill-norand96skip']
out='/opt/testharness/runs/bootwatch7-openwrt.log'
seen=set()
def log(x):
 open(out,'a').write(time.strftime('%F %T ')+x+'\n')
log('WATCH7_START')
while True:
 for d in Ds:
  base='/opt/testharness/runs/'+d+'/output/'
  try: txt=open(base+'run-hyp8.log',errors='replace').read()
  except: continue
  ms=list(re.finditer(r'cyc=(\d+).*?last_pc=([0-9a-f]+)',txt))
  cyc=ret=pc='0'
  if ms:
   m=ms[-1];cyc=m.group(1);ret='?';pc=m.group(2)
  try: u=open(base+'uart.txt',errors='replace').read()
  except: u=''
  for key,pat in [('SLUB','SLUB:'),('TIME','time:'),('CRNG','random: crng init done'),('INIT','Run /init'),('PROCD','procd: - init -'),('SHELL','Please press Enter to activate this console'),('LOGIN','login'),('PANIC','Kernel panic'),('OOPS','Oops')]:
   if pat in u and (d,key) not in seen:seen.add((d,key));log(f'{d} {key} cyc={cyc} pc={pc} ulen={len(u)}')
  for err in ['%Error','g6lc_r68','ASSERT']:
   if err in txt and (d,err) not in seen:seen.add((d,err));log(f'{d} ERR {err} cyc={cyc} pc={pc}')
  for mark in [50_000_000,100_000_000,150_000_000,200_000_000,250_000_000,300_000_000,350_000_000]:
   if ms and int(cyc)>=mark and (d,'M'+str(mark)) not in seen:
    seen.add((d,'M'+str(mark)));log(f'{d} CYC{mark} cyc={cyc} pc={pc} ulen={len(u)}')
 time.sleep(60)
""")
os.system('kill $(cat /tmp/watch7pid 2>/dev/null) 2>/dev/null')
pid=os.spawnl(os.P_NOWAIT,'/usr/bin/python3','python3',str(p))
open('/tmp/watch7pid','w').write(str(pid))
print('watch7pid',pid)
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=20);print(p.stdout); print(p.stderr)
r.close()
