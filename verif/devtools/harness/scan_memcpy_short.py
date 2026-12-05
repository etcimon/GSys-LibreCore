import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
patterns=['8faa08063693','08063693eedd','007ff6930075f713','0ae69a63','8faa']
for fn in ['/opt/testharness/smt2pkg/Image-openwrt-nohvc-zempty-xrd64','/opt/testharness/smt2pkg/Image-openwrt-nohvc-zrone','/opt/testharness/smt2pkg/Image-openwrt-norand-product','/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux']:
 p=Path(fn)
 if not p.exists():continue
 b=p.read_bytes();print(fn,'size',len(b))
 for hx in patterns:
  seq=bytes.fromhex(hx);arr=[];st=0
  while len(arr)<5:
   i=b.find(seq,st)
   if i<0:break
   arr.append(i);st=i+1
  print(hx,[hex(x) for x in arr])
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
