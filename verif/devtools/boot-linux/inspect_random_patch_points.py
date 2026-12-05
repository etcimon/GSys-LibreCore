import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
p=Path('/opt/testharness/runs/fw1cpu-openwrt-norand64sbi1mup/output/fw_payload.elf')
b=p.read_bytes()
print('size',len(b))
for name,va in [('u32',0xffffffff8036138a),('u64',0xffffffff803614a0),('below',0xffffffff8036143e),('grb',0xffffffff8036120a)]:
 foff=0x26000+(va-0xffffffff80000000)
 print(name,hex(va),hex(foff),b[foff:foff+24].hex())
'''
enc=base64.b64encode(remote.encode()).decode()
p=r.run('echo '+enc+' | base64 -d | python3',capture=True,check=False,timeout=30)
print(p.stdout);print(p.stderr[-500:] if p.stderr else '',file=sys.stderr);r.close()
