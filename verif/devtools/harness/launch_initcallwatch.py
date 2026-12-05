import base64,sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
script=r'''
import time,re
from pathlib import Path
D='hyp8-bootwitness-camref-openwrtfastuartdbg600'
out=open('/opt/testharness/runs/initcallwatch-fastdbg.log','a',buffering=1)
out.write(time.strftime('%F %T')+' INITCALLWATCH_START\n')
best={}
for it in range(1200):
 root=Path('/opt/testharness/runs')/D/'output'
 try: uart=(root/'uart.txt').read_text(errors='replace')
 except Exception: uart=''
 cyc='?'
 try:
  for x in reversed((root/'run-hyp8.log').read_text(errors='replace').splitlines()):
   m=re.search(r'\[cycprog\].*cyc=(\d+)',x)
   if m: cyc=m.group(1);break
 except Exception: pass
 rows=[]
 for line in uart.splitlines():
  m=re.search(r'initcall\s+([^\s]+)\s+returned\s+(-?\d+)\s+after\s+(\d+)\s+usecs',line)
  if m: rows.append((int(m.group(3)),m.group(1),int(m.group(2))))
 changed=False
 for us,name,rc in rows:
  key=name
  if key not in best or us!=best[key][0]: changed=True
  best[key]=(us,rc)
 if rows and (changed or it%6==0):
  top=sorted(((v[0],k,v[1]) for k,v in best.items()),reverse=True)[:20]
  out.write(time.strftime('%F %T')+f' {D} cyc={cyc} returns={len(rows)} top='+ '; '.join(f'{n}:{u}us/rc{r}' for u,n,r in top)+'\n')
 if 'Run /init' in uart or 'Please press Enter to activate this console' in uart or 'Kernel panic' in uart or 'Oops' in uart:
  out.write(time.strftime('%F %T')+f' {D} terminal-marker cyc={cyc}\n')
 time.sleep(600)
out.write(time.strftime('%F %T')+' INITCALLWATCH_END\n')
'''
b64=base64.b64encode(script.encode()).decode();r=th.Remote(th.HOST);r.start_master()
cmd='printf %s '+b64+' | base64 -d >/tmp/initcallwatch.py; if [ -f /tmp/initcallwatchpid ]; then kill $(cat /tmp/initcallwatchpid) 2>/dev/null || true; fi; nohup python3 /tmp/initcallwatch.py >/tmp/initcallwatch.err 2>&1 </dev/null & echo $! >/tmp/initcallwatchpid; echo started-$(cat /tmp/initcallwatchpid);'
p=r.run(cmd,capture=True,check=False,timeout=20);print(p.stdout);r.close()
