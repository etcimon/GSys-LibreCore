import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
from pathlib import Path
b=Path('/opt/testharness/smt2pkg/Image-openwrt-patched').read_bytes()
s=b'console=ttyS0,115200n8'
pos=[];i=0
while True:
 j=b.find(s,i)
 if j<0:break
 pos.append(j);i=j+1
print('pos',pos)
for j in pos:
 print('---',j)
 print(repr(b[j-100:j+180]))
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
