import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
remote=r'''
from pathlib import Path
b=Path('/opt/testharness/runs/fw1cpu-fasttime/output/fw_payload.elf').read_bytes()[0x27000:]
want={0x14d:'stimecmp',0xc01:'time',0xc00:'cycle',0x144:'sip',0x104:'sie',0x142:'scause'}
out={k:[] for k in want}
for j in range(0,len(b)-4,2):
 w=int.from_bytes(b[j:j+4],'little')
 csr=w>>20
 if csr in want and (w&0x7f)==0x73 and ((w>>12)&7)!=0:
  if len(out[csr])<30: out[csr].append(0xffffffff80000000+j)
for csr,name in want.items(): print(name,[hex(x) for x in out[csr]],'shown',len(out[csr]))
'''
enc=base64.b64encode(remote.encode()).decode(); p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=60)
print(p.stdout); print(p.stderr[-300:])
r.close()
