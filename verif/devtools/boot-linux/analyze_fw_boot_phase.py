import sys,re,bisect,collections
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAG=sys.argv[1] if len(sys.argv)>1 else 'hyp8-bootwitness-camref-openwrt64sbi1mup'
FW=sys.argv[2] if len(sys.argv)>2 else 'fw1cpu-openwrt-norand64sbi1mup'
MAXC=int(sys.argv[3]) if len(sys.argv)>3 else 60000000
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
bins=collections.defaultdict(collections.Counter)
rets={}
for line in lg.splitlines():
 m=re.search(r'cyc=(\d+).*retired=(\d+).*last_pc=([0-9a-fA-F]+)',line)
 if not m:continue
 cyc=int(m.group(1));ret=int(m.group(2));pc=int(m.group(3),16)
 if cyc>MAXC:continue
 i=bisect.bisect_right(addrs,pc)-1
 sym=(syms[i][1]+'+0x%x'%(pc-syms[i][0])) if i>=0 else '?'
 b=cyc//1000000;bins[b][sym]+=1;rets[b]=ret
for b in sorted(bins):
 tops=', '.join(f'{n}x {s}' for s,n in bins[b].most_common(4))
 print(f'{b:3d}M ret={rets[b]:9d}: {tops}')
