import sys,re
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd="grep -a 'stall-census. periodic' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitrngsstc12-800/output/run-hyp8.log | tail -20"
p=r.run(cmd,capture=True,check=False,timeout=30)
print('cyc ret dret csr dcsr mul dmul mulcsr')
prev=None
for line in p.stdout.splitlines():
 m=re.search(r'cyc=(\d+).*ret=(\d+).*retired ld=\d+ st=\d+ alu=\d+ br=\d+ mul=(\d+) csr=(\d+)',line)
 if not m: continue
 cyc,ret,mul,csr=map(int,m.groups())
 if prev:
  dm=mul-prev[2];dc=csr-prev[3]
  print(cyc,ret,ret-prev[1],csr,dc,mul,dm,round(dm/max(1,dc),2))
 else: print(cyc,ret,'-',csr,'-',mul,'-')
 prev=(cyc,ret,mul,csr)
r.close()
