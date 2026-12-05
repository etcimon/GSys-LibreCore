import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
from pathlib import Path
p=Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zrone');b=p.read_bytes()
for s in [b'console=hvc0',b'earlycon=sbi',b'console=ttyS0,115200n8',b'maxcpus=2']:
 print(s.decode(),b.count(s),b.find(s))
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
