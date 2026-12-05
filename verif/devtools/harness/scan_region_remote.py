import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
import sys
pid=1569250
regions=[(0x7b1aecb87000,0x7b1b0cc00000,'r512'),(0x274ec000,0x12b032000,'heap')]
needles=[b'070701',b'bin/busybox',b'sbin/procd',b'TRAILER!!!']
for base,end,name in regions:
 size=end-base
 print('scan',name,hex(base),hex(end),size/1048576,'MB',flush=True)
 found={n:[] for n in needles}
 # scan heap only first 512MB initially to bound cost
 limit=size if name!='heap' else min(size,512*1024*1024)
 off=0; tail=b''
 with open(f'/proc/{pid}/mem','rb',buffering=0) as f:
  f.seek(base)
  while off<limit:
   n=min(16*1024*1024,limit-off)
   data=tail+f.read(n)
   for needle in needles:
    st=0
    while len(found[needle])<8:
     i=data.find(needle,st)
     if i<0: break
     found[needle].append(off-len(tail)+i);st=i+1
   tail=data[-64:]
   off+=n
 print('result',name,{k.decode():[hex(x) for x in v] for k,v in found.items()},flush=True)
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|sudo -n python3 2>&1',capture=True,check=False,timeout=80);print(p.stdout);r.close()
