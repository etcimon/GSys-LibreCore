import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
from pathlib import Path
b=Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-zrone').read_bytes();base=0xffffffff80000000
for va in [0xffffffff8081b8f0,0xffffffff8081b8f2,0xffffffff8081b8f4]:
 o=va-base;print(hex(va),hex(o),b[o:o+16].hex())
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
