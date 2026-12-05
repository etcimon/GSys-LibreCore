import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
from pathlib import Path
for f in ['/opt/testharness/runs/fw1cpu-openwrt-fastuartdbgnohvc/output/fw_payload.elf','/opt/testharness/runs/fw1cpu-openwrt-leanshnohvc/output/fw_payload.elf']:
 b=Path(f).read_bytes();print(f)
 for s in [b'console=hvc0',b'earlycon=sbi',b'maxcpus=2',b'console=ttyS0,115200n8',b'console=ttyS0 earlycon=uart8250']:
  print(s.decode(),b.count(s),b.find(s))
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
