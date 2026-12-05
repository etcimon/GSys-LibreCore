import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
import re,subprocess,bisect,collections
tag='hyp8-bootwitness-camref-openwrtfastuartdbgnh600'
log='/opt/testharness/runs/'+tag+'/output/run-hyp8.log'
fw='/opt/testharness/runs/fw1cpu-openwrt-fastuartdbgnohvc/output/fw_payload.elf'
rows=[]
for line in subprocess.run(['nm','-n',fw],capture_output=True,text=True).stdout.splitlines():
 p=line.split()
 if len(p)>=3 and p[1] in 'tT': rows.append((int(p[0],16),p[2]))
addrs=[x[0] for x in rows]
def sym(pc):
 i=bisect.bisect_right(addrs,pc)-1
 return rows[i][1] if i>=0 else '?'
hist=collections.Counter();cycles=collections.Counter();last=None
for line in open(log,errors='replace'):
 if 'cycprog' not in line:continue
 m=re.search(r'cyc=(\d+).*last_pc=([0-9a-f]+)',line)
 if not m:continue
 cyc=int(m.group(1));pc=int(m.group(2),16)
 if cyc>29000000:break
 s=sym(pc);hist[s]+=1;cycles[s]=cyc
print('samples',sum(hist.values()))
for s,n in hist.most_common(30):print(n,s,hex(cycles[s]))
print('total pcs distinct',len(hist))
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
