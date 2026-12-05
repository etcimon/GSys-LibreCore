import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
pid=1178074;base=0x76385c286000;end=0x76387c400000
with open(f'/proc/{pid}/mem','rb',buffering=0) as f:
 f.seek(base);data=f.read(64*1024*1024)
for needle in [b'rdinit=/bin/sh',b'uio_pdrv_genirq',b'070701',b'bin/busybox',b'TRAILER!!!']:
 arr=[];st=0
 while len(arr)<12:
  i=data.find(needle,st)
  if i<0:break
  arr.append(i);st=i+1
 print(needle.decode(errors='replace'),[hex(x) for x in arr])
# inspect candidate bootargs areas
for off in [0x1e000,0x20000,0x21000,0x22d70,0x22f00]:
 print('bytes',hex(off),repr(data[off:off+100]))
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|sudo -n python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
