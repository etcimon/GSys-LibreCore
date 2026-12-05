import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
tag=sys.argv[1] if len(sys.argv)>1 else 'hyp8-bootwitness-camref-openwrtminscan600'
fwdir=sys.argv[2] if len(sys.argv)>2 else 'fw1cpu-openwrt-minscan'
limit=int(sys.argv[3]) if len(sys.argv)>3 else 20000000
remote='''
import re,subprocess,bisect,collections
tag=TAGREP;fw='/opt/testharness/runs/FWREP/output/fw_payload.elf';limit=LIMREP
log='/opt/testharness/runs/'+tag+'/output/run-hyp8.log'
rows=[]
for line in subprocess.run(['nm','-n',fw],capture_output=True,text=True).stdout.splitlines():
 p=line.split()
 if len(p)>=3 and p[1] in 'tT': rows.append((int(p[0],16),p[2]))
addrs=[x[0] for x in rows]
def sym(pc):
 i=bisect.bisect_right(addrs,pc)-1
 return rows[i][1] if i>=0 else '?'
hist=collections.Counter();first={};last={}
for line in open(log,errors='replace'):
 if 'cycprog' not in line:continue
 m=re.search(r'cyc=(\d+) hart=0 retired=\d+ last_pc=([0-9a-f]+)',line)
 if not m:continue
 cyc=int(m.group(1));pc=int(m.group(2),16)
 if cyc>limit:break
 s=sym(pc);hist[s]+=1;first.setdefault(s,cyc);last[s]=cyc
print('samples',sum(hist.values()),'symbols',len(rows),'limit',limit)
for s,n in hist.most_common(30):print(n,s,'first',first[s],'last',last[s])
'''
remote=remote.replace('TAGREP',repr(tag)).replace('FWREP',fwdir).replace('LIMREP',str(limit))
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
