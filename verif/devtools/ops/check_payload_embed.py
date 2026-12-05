import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote='''
from pathlib import Path
fw=Path('/opt/testharness/runs/fw1cpu-openwrt-fastuartsh12m/output/fw_payload.elf').read_bytes()
imgp=Path('/opt/testharness/smt2pkg/Image-openwrt-norand-product')
print('image exists',imgp.exists(),'size',imgp.stat().st_size if imgp.exists() else 0)
if imgp.exists():
 img=imgp.read_bytes()
 for n in (32,64,256,1024):
  print('find first',n,hex(fw.find(img[:n])))
 print('image tail size',len(img),'fw size',len(fw))
 print('riscv magic positions',[hex(i) for i in range(len(fw)) if fw.startswith(b'RISCV',i)][:10])
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+' | base64 -d | python3',capture=True,check=False,timeout=20);print(p.stdout);r.close()
