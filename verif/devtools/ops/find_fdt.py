import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
for tag in ['fw1cpu-fasttime','fw1cpu-stage']:
 b=Path('/opt/testharness/runs/'+tag+'/output/fw_payload.elf').read_bytes()
 magic=bytes.fromhex('d00dfeed'); out=[]; st=0
 while len(out)<10:
  j=b.find(magic,st)
  if j<0: break
  out.append(j);st=j+1
 print(tag,[hex(x) for x in out])
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=30)
print(p.stdout);print(p.stderr[-200:]);r.close()
