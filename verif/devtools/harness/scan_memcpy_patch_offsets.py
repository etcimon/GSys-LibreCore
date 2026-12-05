import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
seq=bytes.fromhex('aa8f93360608ddee93f67f0013f77500639ae60a')
for fn in ['/opt/testharness/smt2pkg/Image-openwrt-nohvc-zempty-xrd64','/opt/testharness/smt2pkg/Image-openwrt-nohvc-zrone','/opt/testharness/smt2pkg/Image-openwrt-norand-product']:
 p=Path(fn)
 if not p.exists():print(fn,'missing');continue
 b=p.read_bytes();arr=[];st=0
 while 1:
  i=b.find(seq,st)
  if i<0:break
  arr.append(i);st=i+1
 print(fn,'size',len(b),'hits',[hex(x) for x in arr])
 for i in arr[:3]:print(' around',hex(i),b[i:i+80].hex())
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
