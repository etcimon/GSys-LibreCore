import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
from pathlib import Path
p=Path('/opt/testharness/smt2pkg/Image-openwrt-nohvc-patched');b=p.read_bytes()
base=0xffffffff80000000
for name,va in [('u32',0xffffffff8036138a),('below',0xffffffff8036143e),('u64',0xffffffff803614a0)]:
 for off in [va-base,(va-base)+0x200000,(va-base)-0x200000]:
  print(name,hex(off),b[off:off+12].hex())
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
