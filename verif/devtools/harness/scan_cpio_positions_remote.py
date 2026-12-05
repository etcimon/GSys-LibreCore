import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
pid=1569250;base=0x7b1aecb87000;end=0x7b1b0cc00000
with open(f'/proc/{pid}/mem','rb',buffering=0) as f:
 f.seek(base);data=f.read(64*1024*1024)  # enough to cover embedded + external region
# all magics in first 48MB, grouped spacing
pos=[];st=0
while 1:
 i=data.find(b'070701',st)
 if i<0 or i>48*1024*1024:break
 pos.append(i);st=i+1
print('count48',len(pos),'first30',[hex(x) for x in pos[:30]])
print('near32m',[hex(x) for x in pos if 0x1f00000<=x<0x2100000][:40])
print('gaps_first',' '.join(hex(pos[i+1]-pos[i]) for i in range(min(25,len(pos)-1))))
for i in [pos[0]]+[x for x in pos if 0x1f00000<=x<0x2100000][:3]:
 h=data[i:i+110]
 try:
  vals=[int(h[6+j*8:14+j*8],16) for j in range(13)]
  body=vals[6];nl=vals[11]
  name=data[i+110:i+110+min(nl,100)]
  print('candidate',hex(i),'body',hex(body),'nl',nl,'name',repr(name))
 except Exception as e:print('candidate',hex(i),'parseerr',e,repr(h[:40]))
# scan exact external archive magic+first header name possibilities by printing bytes at positions aligned around 32MB
for off in [0x2000000,0x2001000,0x200b000,0x200b722]:
 print('bytes',hex(off),repr(data[off:off+160]))
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|sudo -n python3 2>&1',capture=True,check=False,timeout=25);print(p.stdout);r.close()
