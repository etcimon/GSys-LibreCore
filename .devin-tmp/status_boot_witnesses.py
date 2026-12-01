import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
from pathlib import Path
import re,subprocess
tags=['hyp8-bootwitness-camref-openwrtblshzfast500','hyp8-bootwitness-camref-openwrtinitzfast800','hyp8-bootwitness-camref-openwrtinitzlog8-800','hyp8-bootwitness-camref-openwrtblshzrone500','hyp8-bootwitness-camref-openwrtinitzrone800','hyp8-bootwitness-camref-canonical2500r']
print('automation:')
p=subprocess.run(['ps','-eo','pid,args'],capture_output=True,text=True)
for line in p.stdout.splitlines():
 if ('bootwatch_active.py' in line or 'auto-ingest-active.sh' in line or 'autostop-diag.py' in line) and 'grep' not in line: print(line.strip())
for t in tags:
 print('===',t)
 lp=Path('/opt/testharness/runs')/t/'output/run-hyp8.log'
 if lp.is_file():
  cyc='?'
  for ln in lp.read_text(errors='replace').splitlines()[-80:]:
   if 'cycprog' in ln and 'cyc=' in ln: cyc=ln.strip()
  print(cyc)
 up=Path('/opt/testharness/runs')/t/'output/uart.txt'
 if up.is_file():
  lines=up.read_text(errors='replace').splitlines();print('uart_lines',len(lines));print(chr(10).join(lines[-25:]))
 else: print('no uart')
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
