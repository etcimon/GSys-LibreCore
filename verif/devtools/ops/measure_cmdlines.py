import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd=r'''
python3 - <<'PY2'
from pathlib import Path
for t in ['hyp8-bootwitness-camref-openwrtinitblj12-800','hyp8-bootwitness-camref-openwrtinitxrd64-800','hyp8-bootwitness-camref-openwrtinitxrdl7-800']:
 s=Path('/opt/testharness/runs/'+t+'/output/uart.txt').read_text(errors='replace')
 line=next((x for x in s.splitlines() if 'Kernel command line:' in x),'')
 val=line.split('Kernel command line: ',1)[1] if line else ''
 print(t,len(val),repr(val[-120:]))
PY2
'''
p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
