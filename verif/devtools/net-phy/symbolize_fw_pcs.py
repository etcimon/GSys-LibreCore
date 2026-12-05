import sys,re,bisect,collections
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAG=sys.argv[1] if len(sys.argv)>1 else 'hyp8-bootwitness-camref-openwrtfastdbg600'
FW=sys.argv[2] if len(sys.argv)>2 else 'fw1cpu-openwrt-fastdbg'
r=th.Remote(th.HOST);r.start_master()
fw='/opt/testharness/runs/'+FW+'/output/fw_payload.elf'
log='/opt/testharness/runs/'+TAG+'/output/run-hyp8.log'
nm=r.run('nm -n '+fw+' 2>/dev/null',capture=True,check=False,timeout=15).stdout
lg=r.run('grep cycprog '+log+' 2>/dev/null',capture=True,check=False,timeout=15).stdout
r.close()
syms=[]
for line in nm.splitlines():
 p=line.split()
 if len(p)>=3:
  try:syms.append((int(p[0],16),p[2]))
  except:pass
syms.sort();addrs=[x[0] for x in syms]
rows=[]
for line in lg.splitlines():
 m=re.search(r'cyc=(\d+).*retired=(\d+).*last_pc=([0-9a-fA-F]+)',line)
 if not m:continue
 cyc=int(m.group(1));ret=int(m.group(2));pc=int(m.group(3),16)
 i=bisect.bisect_right(addrs,pc)-1
 if i>=0:
  base,name=syms[i];sym=name+'+0x%x'%(pc-base)
 else:sym='?'
 rows.append((cyc,ret,pc,sym))
for x in rows[-80:]:print('%8.2fM ret=%d pc=%x %s'%(x[0]/1e6,x[1],x[2],x[3]))
print('--- top symbols ---')
c=collections.Counter(x[3].split('+')[0] for x in rows)
for n,k in c.most_common(25):print(n,k)
