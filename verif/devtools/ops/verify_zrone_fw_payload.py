import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
from pathlib import Path
base=0xffffffff80000000;po=0x1f000
for fwdir in ['fw1cpu-openwrt-blshzrone','fw1cpu-openwrt-initzrone']:
 b=(Path('/opt/testharness/runs')/fwdir/'output/fw_payload.elf').read_bytes();print('===',fwdir)
 for name,va in [('u8',0xffffffff8036121e),('u16',0xffffffff803612d2),('u32',0xffffffff8036138a),('below',0xffffffff8036143e),('u64',0xffffffff803614a0)]:
  f=po+(va-base);print(name,b[f:f+8].hex())
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
