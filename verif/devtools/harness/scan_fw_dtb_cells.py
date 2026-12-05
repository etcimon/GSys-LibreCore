import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote='''
from pathlib import Path
import hashlib
b=Path('/opt/testharness/runs/fw1cpu-fasttime/output/fw_payload.elf').read_bytes()
off=0x1f000; size=0x843; d=b[off:off+size]
patterns={
 'memreg': bytes.fromhex('00000000800000000000000010000000'),
 'memsize': (0x10000000).to_bytes(4,'big'),
 'timebase32768': (32768).to_bytes(4,'big'),
 'bootargs': b'console=ttyS0,115200 earlycon=sbi maxcpus=1 nokaslr rdinit=/init loglevel=7' + bytes([0]),
}
for name,p in patterns.items():
 pos=[]; i=0
 while True:
  j=d.find(p,i)
  if j<0: break
  pos.append(j); i=j+1
 print(name,[hex(x) for x in pos], 'len',len(p))
print('dtbsha',hashlib.sha256(d).hexdigest())
'''
try:
 enc=base64.b64encode(remote.encode()).decode()
 p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=20); print(p.stdout); print(p.stderr)
finally:r.close()
