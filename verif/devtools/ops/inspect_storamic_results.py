import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote=r'''
from pathlib import Path
import json,os
runs=Path('/opt/testharness/runs')
for d in sorted(runs.glob('hyp8-storamic*')):
 print('===',d.name)
 out=d/'output'
 for fn in ['results.json','storamic-ckpt-results.json','summary.txt']:
  p=out/fn
  if p.is_file():
   txt=p.read_text(errors='replace')
   print('---',fn,'len',len(txt))
   print(txt[:4000])
 for pat in ['*.log','output/*.log']:
  pass
 logs=sorted(out.glob('*.log'))[:20]
 for lp in logs:
  print('log',lp.name,'size',lp.stat().st_size)
  txt=lp.read_text(errors='replace')
  print(' tail:',txt[-1200:])
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=60);print(p.stdout);r.close()
