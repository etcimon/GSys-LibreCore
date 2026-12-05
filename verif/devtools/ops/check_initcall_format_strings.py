import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote=r'''
from pathlib import Path
p=Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zrone')
b=p.read_bytes()
for s in [b'calling  %pS @ %i\n',b'initcall %pS returned %d after %lld usecs\n']:
 print(s, 'count',b.count(s),'offs',[hex(i) for i in [b.find(s),b.rfind(s)] if i>=0][:4])
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
