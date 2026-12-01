import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
from pathlib import Path
for f in ['/opt/testharness/runs/bootwatch-active.log','/opt/testharness/runs/autostop-diag.log']:
 print('===',f)
 p=Path(f)
 if p.is_file(): print(chr(10).join(p.read_text(errors='replace').splitlines()[-120:]))
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
