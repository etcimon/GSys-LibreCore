import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
pid=1569250
base=0x7b1adc021000; end=0x7b1ae0000000; size=end-base
with open(f'/proc/{pid}/mem','rb',buffering=0) as f:
 f.seek(base); data=f.read(size)
print('read',len(data))
needle=b'070701'
pos=[];st=0
while 1:
 i=data.find(needle,st)
 if i<0: break
 pos.append(i);st=i+1
print('hits',len(pos),'first',[hex(x) for x in pos[:20]])
for i in pos[:8]:
 chunk=data[max(0,i-64):i+256]
 printable=''.join(chr(c) if 32<=c<127 else '.' for c in chunk)
 print('at',hex(i),printable[:300])
# search well-known names
for needle in [b'bin/busybox',b'sbin/procd',b'etc/inittab',b'TRAILER!!!']:
 arr=[];st=0
 while 1:
  i=data.find(needle,st)
  if i<0: break
  arr.append(i);st=i+1
 print(needle.decode(),len(arr),[hex(x) for x in arr[:10]])
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|sudo -n python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
