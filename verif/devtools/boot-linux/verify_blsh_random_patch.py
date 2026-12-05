import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
from pathlib import Path
for fwdir in ['fw1cpu-openwrt-blsh','fw1cpu-openwrt-blsh1mscan','fw1cpu-openwrt-fastdbg','fw1cpu-openwrt-leanshnohvc']:
 p=Path('/opt/testharness/runs/'+fwdir+'/output/fw_payload.elf')
 if not p.exists():continue
 b=p.read_bytes();print('===',fwdir,len(b))
 for name,va in [('u32',0xffffffff8036138a),('u64',0xffffffff803614a0),('below',0xffffffff80361500),('vc_lines',0xffffffff8081b8f0)]:
  # try both common payload offsets
  for po in [0x26000,0x21000]:
   f=po+(va-0xffffffff80000000)
   if f+8<=len(b):print(name,hex(po),hex(f),b[f:f+8].hex())
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
