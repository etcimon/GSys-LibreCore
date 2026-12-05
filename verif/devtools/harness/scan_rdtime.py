import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
remote = r"""
from pathlib import Path
b=Path('/opt/testharness/runs/fw1cpu-fasttime/output/fw_payload.elf').read_bytes()[0x27000:]
for name,pat in [('t0',bytes.fromhex('f32210c0')),('t1',bytes.fromhex('f32310c0')),('a0',bytes.fromhex('f32510c0')),('a5',bytes.fromhex('f32710c0'))]:
 pos=[]; st=0
 while len(pos)<20:
  j=b.find(pat,st)
  if j<0: break
  pos.append(0xffffffff80000000+j); st=j+1
 print(name,[hex(x) for x in pos])
"""
import base64
enc=base64.b64encode(remote.encode()).decode()
p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=25)
print(p.stdout); print(p.stderr[-500:])
r.close()
