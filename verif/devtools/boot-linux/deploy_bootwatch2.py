import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
script=r'''#!/usr/bin/env python3
import os,re,time
TAGS=[('fast','hyp8-bootwitness-iqkill-fasttime',120000000),('canonical','hyp8-bootwitness-iqkill-canonical400',400000000),('small','hyp8-bootwitness-iqkill-fastsmall',250000000),('trust','hyp8-bootwitness-iqkill-fasttrust',160000000),('trustsmall','hyp8-bootwitness-iqkill-fasttrustsmall',160000000)]
OUT='/opt/testharness/runs/bootwatch2-iqkill-openwrt.log'
seen=set()
def scan(tag):
 p=f'/opt/testharness/runs/{tag}/output/run-hyp8.log'; u=f'/opt/testharness/runs/{tag}/output/uart.txt'
 data=open(p,errors='replace').read() if os.path.exists(p) else ''
 ud=open(u,errors='replace').read() if os.path.exists(u) else ''
 ms=list(re.finditer(r'\[cycprog\].*cyc=(\d+).*retired=(\d+).*last_pc=([0-9a-f]+)',data))
 cyc,ret,pc=(int(ms[-1].group(1)),int(ms[-1].group(2)),ms[-1].group(3)) if ms else (0,0,'0')
 counts=(data.count('g6lc_r68_iqleg_head_only'),data.count('%Error'),data.count('Assertion failed'),ud.count('Oops'),ud.count('Kernel panic'))
 marks=[]
 for name,s in [('MEM','Memory:'),('CRNG','random: crng init done'),('FREE','Freeing unused'),('INIT','Run /sbin/init'),('LOGIN','login:'),('SHELL','Please press Enter')]:
  if s in ud: marks.append((name,ud.find(s)))
 return cyc,ret,pc,len(ud),counts,marks
with open(OUT,'a') as out:
 out.write('WATCH2_START '+time.strftime('%F %T')+'\n'); out.flush()
 while True:
  for nm,tag,budget in TAGS:
   try: cyc,ret,pc,ulen,counts,marks=scan(tag)
   except Exception as e: continue
   if any(counts) and (nm,'fault') not in seen:
    seen.add((nm,'fault')); out.write(f'{nm} FAULT cyc={cyc} ret={ret} pc={pc} counts={counts}\n')
   for mark,idx in marks:
    if (nm,mark) not in seen:
     seen.add((nm,mark)); out.write(f'{nm} UART_{mark} cyc={cyc} ret={ret} idx={idx} ulen={ulen}\n')
   for m in (50000000,80000000,100000000,120000000,160000000,183000000,250000000,400000000):
    if cyc>=m and (nm,'cyc',m) not in seen:
     seen.add((nm,'cyc',m)); out.write(f'{nm} CYC{m} cyc={cyc} ret={ret} pc={pc} ulen={ulen}\n')
   if cyc>=budget and (nm,'done') not in seen:
    seen.add((nm,'done')); out.write(f'{nm} DONE cyc={cyc} ret={ret} pc={pc} ulen={ulen}\n')
   out.flush()
  time.sleep(120)
'''
enc=base64.b64encode(script.encode()).decode()
cmd='echo '+enc+' | base64 -d > /opt/testharness/runs/watch_openwrt_boots2.py; chmod +x /opt/testharness/runs/watch_openwrt_boots2.py; pgrep -f watch_openwrt_boots2.py >/dev/null || (setsid nohup python3 /opt/testharness/runs/watch_openwrt_boots2.py >/opt/testharness/runs/watch_openwrt_boots2.nohup 2>&1 </dev/null & echo started); pgrep -af watch_openwrt_boots2.py'
p=r.run(cmd,check=False,capture=True,timeout=20); print(p.stdout)
r.close()
